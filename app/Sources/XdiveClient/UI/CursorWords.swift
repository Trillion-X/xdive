import CoreGraphics
import Foundation
import ScreenLookMacChrome
import XdiveCore

/// Cursors changed in words: the person tells an AI, and the AI asks here ("make yours huge", "hide everyone but Juno").
extension LiveCursors {
    /// Why nothing was changed, in words for the AI.
    struct No: Error, Equatable { let says: String }

    /// Does all of it, or nothing and says why. `place` is where `at` is on the screens. With nothing to change it says how it is
    /// now. The person sees what changed, with a way back.
    func change(_ ask: CursorChange, place: CGPoint? = nil) throws -> String {
        var who = try whose(ask.who ?? [], by: ask.by), but = Whose()
        if let words = ask.but?.nonEmpty {
            but = try whose(words, by: ask.by)
            who.called += " but \(but.called)"
        }
        let choice = try read(ask, place)
        var says = told(choice, of: who)
        if ask.back == true {
            guard who.names.allSatisfy({ settings.value(\.place, for: $0.dropFirst().filter(CursorSettings.isMany)) == nil }) else {
                throw No(says: "\(who.called) was put there together with others. To let all of them go, give who everyone.")
            }
            says.append(who.says("goes where it works again", "go where they work again"))
        }

        // Validate motion BEFORE mutating settings so invalid calls remain atomic.
        let playRow: (name: String, row: MotionLook)? = try ask.play.map { ($0, try self.motion($0)) }

        let isOwn = who.names == actors.first { $0.goes(by: ask.by) }.map { [names(of: $0)] }
        let words = says.count == 1 ? says[0] : who.says("looks different", "look different")
        if !says.isEmpty {
            change(isOwn ? words : "\(look(of: ask.by).name): \(words)", at: shown.first { goes($0, by: ask.by) }, waits: true) { settings in
                let others = but.names.map { ($0[0], settings.now(for: $0, usual: usual)) }
                settings.choose(choice, forget: .init(place: ask.back == true ? .zero : nil), for: who.names.map { $0[0] },
                                but: Dictionary(others, uniquingKeysWith: { first, _ in first }))
            }
        }
        // Only explicit `show: .all` creates a join hold and materializes quiet MCP AIs synchronously before `play`.
        // Play-only requests keep existing semantics (refusing when no cursor is visible).
        if choice.show == .all {
            materializeForJoin(who.names, but: Set(but.names.compactMap(\.first)), by: ask.by, now: BuddyModel.now)
        } else if choice.show == CursorSettings.Show.none {
            unjoinFromScreen(who.names, but: Set(but.names.compactMap(\.first)))
        }
        if let playRow {
            let those = shown.filter { who.has(names(of: $0)) && !but.has(names(of: $0)) }
            guard !those.isEmpty else {
                let hint = settings.showsEverybody ? "" : " All cursors are turned off; pass show \"all\" to join on screen."
                throw No(says: "\(who.called) has no cursor on the screen now, so nobody would see it.\(hint)")
            }
            those.forEach { play(playRow.name, on: $0.actor.id) }
            if says.isEmpty { return "\(who.called): \(playRow.row.words.startingSmall)." }
            says.append("\(who.called): \(playRow.row.words.startingSmall)")
        }
        guard !says.isEmpty else { return isNow(who) }
        return says.joined(separator: ". ") + ". The person can take it back with one click."
    }

    // MARK: Whose

    private static let itself = ["you", "self", "me"], all = ["everyone", "everybody", CursorSettings.everybody]

    /// Whose cursors are meant: everything each goes by in the settings, the most exact first, and what they are called together.
    private struct Whose {
        var names: [[String]] = []
        var called = ""
        func says(_ one: String, _ several: String) -> String { "\(called) \(names.count == 1 ? one : several)" }
        func has(_ somebody: [String]) -> Bool { names.contains { somebody.contains($0[0]) } }
    }

    private func whose(_ words: [String], by: String) throws -> Whose {
        var who = Whose(), called: [String] = []
        for word in words.nonEmpty ?? [Self.itself[0]] {
            let key = CursorSettings.key(word), isItself = Self.itself.contains(key)
            let these = actors.filter { actor in
                isItself ? actor.goes(by: by) : [actor.id, actor.name, ActiveActors.shortName(for: actor.name)].contains { CursorSettings.key($0) == key }
            }
            if Self.all.contains(key) {
                who.names.append([CursorSettings.everybody])
                called.append("Everyone")
            } else if let one = these.first {
                who.names += these.map(names(of:))
                called.append(ActiveActors.shortName(for: one.name))
            } else if let program = program(word) {
                who.names.append([CursorSettings.app(program), CursorSettings.everybody])
                called.append("Everyone in \(word)")
            } else {
                let here = Self.list(seen.map { ActiveActors.shortName(for: $0.name) } + programs + Array(Self.all.prefix(1)))
                throw No(says: (isItself ? "You have no cursor here." : "Nobody here is called \"\(word)\".") + " who takes \(here).")
            }
        }
        who.called = Self.list(called)
        return who
    }

    /// Where somebody works, and which program they are.
    private var programs: [String] { Set(seen.compactMap(app(of:))).union(seen.compactMap(\.provider)).sorted() }

    private func program(_ word: String) -> String? {
        programs.first { CursorSettings.key($0) == CursorSettings.key(word) }
            ?? seen.compactMap(\.provider).first { ProviderBrand.resolve($0) == ProviderBrand.resolve(word) }
    }

    // MARK: What

    private func read(_ ask: CursorChange, _ place: CGPoint?) throws -> CursorSettings.Choice {
        let parts = try ask.parts.map { try Set($0.map { try Self.word($0, of: "parts") as CursorSettings.Part }) }
        if let parts, parts.isDisjoint(with: [.arrow, .face, .name]) {
            throw No(says: "Something of it is always there: arrow, face or name. To see nothing of it, give show none.")
        }
        for (what, motion) in ask.moves ?? [:] {
            guard usual.moves?[what] != nil else { throw No(says: "There is no \"\(what)\". \(whens)") }
            if motion != Self.noMotion { _ = try self.motion(motion) }
        }
        return .init(show: try ask.show.map { try Self.word($0, of: "show") }, parts: parts,
                     size: ask.size.map { min(max($0, look.sizes.least), look.sizes.most) }, place: place, moves: ask.moves?.nonEmpty, things: ask.things)
    }

    private static func word<Word: RawRepresentable<String> & CaseIterable>(_ said: String, of field: String) throws -> Word {
        guard let word = Word(rawValue: CursorSettings.key(said)) else {
            throw No(says: "\(field) takes \(list(Word.allCases.map(\.rawValue))), not \"\(said)\".")
        }
        return word
    }

    /// The motions a cursor can make where it is.
    private var motions: [String: MotionLook] { MacLook.current.rows(MotionsLook.self).rows.filter { $0.value.for == "do" } }

    private func motion(_ name: String) throws -> MotionLook {
        guard let row = motions[name] else { throw No(says: "There is no motion \"\(name)\". \(motionsAre)") }
        return row
    }

    // MARK: Told

    /// What a choice means for them, a sentence for each thing.
    private func told(_ choice: CursorSettings.Choice, of who: Whose) -> [String] {
        var says: [String] = []
        switch choice.show {
        case .all?: says.append(who.says("is shown", "are shown"))
        case .needsMe?: says.append(who.says("only comes with a question", "only come with a question"))
        case CursorSettings.Show.none?: says.append(who.says("is hidden", "are hidden"))
        case nil: break
        }
        if let size = choice.size { says.append(who.says("is", "are") + (size == 1 ? " as big as usual" : " \(size.formatted()) times as big")) }
        if let parts = choice.parts { says.append(who.says("shows", "show") + " only " + Self.list(CursorSettings.Part.allCases.filter(parts.contains).map(\.rawValue))) }
        if choice.place != nil { says.append(who.says("stays there now", "stay there now")) }
        if let things = choice.things { says.append("What \(who.called.hasPrefix("Everyone") ? who.called.startingSmall : who.called) put on the screen \(things ? "shows" : "is hidden")") }
        for (what, motion) in (choice.moves ?? [:]).sorted(by: { $0.key < $1.key }) {
            says.append("\(who.called), \(look.moves[what]?.when?.startingSmall ?? what): \(motions[motion]?.words.startingSmall ?? "holds still")")
        }
        return says
    }

    /// How they look now, and the words there are to change it. With everyone, also who looks different.
    private func isNow(_ who: Whose) -> String {
        let others = who.names.contains([CursorSettings.everybody]) ? seen.map(names(of:)).filter { settings.choices[$0[0]] != nil } : []
        let says = (who.names + others).flatMap { names in
            let called = names == [CursorSettings.everybody] ? "Everyone" : actors.first { CursorSettings.key($0.lastingKey) == names[0] }.map { ActiveActors.shortName(for: $0.name) }
            return told(settings.now(for: names), of: Whose(names: [names], called: called ?? who.called))
        }
        let hiddenHint = !settings.showsEverybody && who.names.allSatisfy { settings.now(for: $0).show == CursorSettings.Show.none }
            ? "\nAll cursors are currently hidden. Call xdive_cursor with show \"all\" to join on screen without unhiding other cursors."
            : ""
        return "\(says.nonEmpty?.joined(separator: ". ") ?? who.says("looks as usual", "look as usual")).\(hiddenHint)\n\(whens)\n\(motionsAre)"
    }

    private var whens: String { "when takes \(Self.list((usual.moves ?? [:]).keys.sorted()))." }
    private var motionsAre: String { "The motions are \(Self.list(motions.keys.sorted() + [Self.noMotion]))." }

    private static func list(_ words: [String]) -> String {
        words.count < 2 ? words.joined() : words.dropLast().joined(separator: ", ") + " and " + words.last!
    }
}

extension ClientSession {
    /// `cursor.change`: done, or not, and told in words.
    func changeCursors(_ ask: CursorChange) {
        guard seenCmds.take(ask.cmd_id) else {
            events.log("cmd \(ask.cmd_id): delivered again, not run")
            return
        }
        let mapping = latest ?? Displays.mapping(for: ownDisplay)
        let place = ask.at.flatMap { $0.count == 2 ? mapping.toGlobal($0[0], $0[1]) : nil }.map { CGPoint(x: $0.x, y: $0.y) }
        DispatchQueue.main.async {
            MainActor.assumeIsolated { () -> Void in
                do {
                    guard let cursors = self.overlay?.cursors else { throw LiveCursors.No(says: "Nobody has a cursor here.") }
                    self.answer(ask.cmd_id, CursorChanged(says: try cursors.change(ask, place: place)))
                } catch {
                    self.answer(ask.cmd_id, ok: false, CursorChanged(says: (error as? LiveCursors.No)?.says ?? "\(error)"))
                }
            }
        }
    }
}

private extension String {
    var startingSmall: String { prefix(1).lowercased() + dropFirst() }
}
