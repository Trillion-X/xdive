import Combine
import SwiftUI
import XdiveCore

/// Whose things are on your screen: the drawings, stickers and notes each person and AI put there. You hide, show or take off
/// what one of them made. What you choose is kept beside what you chose for their cursor (`CursorSettings`).
@MainActor
public final class WhoseThings: ObservableObject {
    public struct Somebody: Identifiable, Equatable {
        /// What they go by in the settings.
        public let id: String
        public let name: String
        /// Whose face it is: yours is your profile's.
        public let face: String
        public let isYou: Bool
        /// Nil: you, a friend, or an AI that has left.
        public let actor: ActorSeen?
        /// "2 drawings, 1 sticker". Empty: nothing now, but you hid what they make.
        public let what: String
        public let isShown: Bool
        /// The names their things were made under.
        let makers: Set<String>

        public var whose: String { isYou ? "Your" : name + "'s" }
    }

    /// Everybody who has something there, and everybody whose things you hid. You come first.
    @Published public private(set) var people: [Somebody] = []
    /// Your profile's name, and what your own things are made under, besides the names the parts of the app use.
    public var yours: () -> (name: String, id: String)? = { nil }
    /// What is on the drawing panel now.
    public lazy var look: () async -> [ScreenLayerHostController.MadeThing] = { [panel] in await panel.whose() }

    private let cursors: LiveCursors
    private let marks: LiveMarks
    private let panel: ScreenLayerHostController
    private let stickers: StickerDirectOverlayController
    private var settings: CursorSettings { cursors.settings }
    /// What was on the drawing panel when it was last asked.
    private var onPanel: [ScreenLayerHostController.MadeThing] = []
    /// Taken off, until the line that brings it back is gone.
    private var going: Set<String> = []
    /// Their faces as pictures for the drawing bar, drawn once each time you draw.
    private var faces: [String: String] = [:]
    private var watch: Task<Void, Never>?
    private var watching: Set<AnyCancellable> = []

    private static let you = "actor:me", alsoYou: Set = [you, "actor:human", "actor:person", "actor:local"]

    init(cursors: LiveCursors, marks: LiveMarks, panel: ScreenLayerHostController, stickers: StickerDirectOverlayController) {
        (self.cursors, self.marks, self.panel, self.stickers) = (cursors, marks, panel, stickers)
        marks.shows = { [weak self] in self?.shows($0) ?? true }
        panel.onInteractiveChanged = { [weak self] on in MainActor.assumeIsolated { self?.youDraw(on) } }
        panel.onOnly = { [weak self] id in
            MainActor.assumeIsolated { if let self, let one = self.people.first(where: { $0.id == id }) { self.toggleOnly(one) } }
        }
        // Both say so just before they change.
        settings.objectWillChange.merge(with: cursors.knows).receive(on: DispatchQueue.main).sink { [weak self] in
            MainActor.assumeIsolated { self?.tell() }
        }.store(in: &watching)
    }

    // MARK: Asking

    /// Whether you want to see what was made under this name.
    public func shows(_ maker: String) -> Bool { settings.now(for: names(of: maker)).things ?? true }
    /// False: you hid everybody's, so only those you chose show.
    public var showsEverybodys: Bool { settings.now(for: [CursorSettings.everybody]).things ?? true }

    /// Looks what is there now.
    public func refresh() async {
        onPanel = await look()
        count()
    }

    func of(_ actor: ActorSeen) -> Somebody? { people.first { $0.actor?.id == actor.id } }

    // MARK: Changing

    public func toggle(_ one: Somebody) { show(!one.isShown, one)(settings) }
    public func toggleOnly(_ one: Somebody) { showsEverybodys ? only(one)(settings) : showEverybodys() }
    public func showEverybodys() { settings.choose(.init(), forget: .init(things: true), for: [CursorSettings.everybody]) }

    /// Takes off everything they made. It is gone for good once the line that brings it back is.
    public func takeOff(_ one: Somebody, at cursor: LiveCursor? = nil) {
        let before = settings.choices[one.id]?.things
        going.insert(one.id)
        cursors.change("\(one.whose) things are gone", at: cursor, then: { [weak self] in
            guard let self else { return }
            for maker in one.makers { marks.clear(by: maker, ids: []) }
            stickers.stickers.filter { one.makers.contains($0.madeBy) }.forEach { self.stickers.clear(id: $0.id) }
            panel.takeAway(one.makers.sorted())
            onPanel.removeAll { one.makers.contains($0.by) }
            going.remove(one.id)
            // What they make from now on shows as it did before.
            settings.choose(.init(things: before), forget: .init(things: true), for: [one.id])
        }, show(false, one))
    }

    /// The same three from the menu of their cursor, each with a way back.
    func menu(_ one: Somebody, at cursor: LiveCursor) -> [(title: String, symbol: String, choose: () -> Void)] {
        let hide = one.isShown
        return [
            (hide ? "Hide it" : "Show it again", hide ? "eye.slash" : "eye", { [cursors] in
                cursors.change("\(one.whose) things are \(hide ? "hidden" : "back")", at: cursor, self.show(!hide, one))
            }),
            (showsEverybodys ? "Show only this" : "Show everybody's again", "person", { [cursors, showsEverybodys] in
                if showsEverybodys { cursors.change("Only \(one.whose) things show", at: cursor, self.only(one)) } else { self.showEverybodys() }
            }),
            ("Take it off the screen", "eraser", { self.takeOff(one, at: cursor) }),
        ]
    }

    private func show(_ shown: Bool, _ one: Somebody) -> (CursorSettings) -> Void {
        // As it is without a choice for them: then there is none.
        let others = Array(names(of: one.makers.first ?? one.id).dropFirst())
        let isUsual = (settings.now(for: others).things ?? true) == shown
        return { $0.choose(.init(things: isUsual ? nil : shown), forget: .init(things: true), for: [one.id]) }
    }

    private func only(_ one: Somebody) -> (CursorSettings) -> Void {
        {
            $0.choose(.init(things: false), for: [CursorSettings.everybody])
            $0.choose(.init(things: true), for: [one.id])
        }
    }

    // MARK: Who is who

    private func isYou(_ maker: String) -> Bool {
        let key = CursorSettings.key(maker)
        return Self.alsoYou.contains(key) || (yours()?.id).map(CursorSettings.key) == key
    }

    private func actor(_ maker: String) -> ActorSeen? {
        let key = CursorSettings.key(maker)
        return cursors.actors.first { $0.goes(by: maker) }
            ?? cursors.actors.first { CursorSettings.key($0.id) == key || CursorSettings.key(ActiveActors.shortName(for: $0.name)) == key }
    }

    /// Everything they go by in the settings, the most exact first.
    private func names(of maker: String) -> [String] {
        if isYou(maker) { return [Self.you, CursorSettings.everybody] }
        return actor(maker).map(cursors.names(of:)) ?? [CursorSettings.key(maker), CursorSettings.everybody]
    }

    /// What somebody is called who is no AI here now.
    private func name(of maker: String) -> String {
        if let friend = cursors.friend(maker) { return friend }
        if ActiveActors.isInternalTransportID(maker) { return "An AI" }
        let last = (maker.split(separator: ":").last.map(String.init) ?? maker).replacingOccurrences(of: "-", with: " ")
        return last.lowercased() == "xdive" ? "xdive" : last.prefix(1).uppercased() + last.dropFirst()
    }

    // MARK: Telling

    /// Everything that draws hears whose things show.
    private func tell() {
        stickers.shows = { [weak self] in self?.shows($0) ?? true }
        count()
    }

    private func tellPanel() {
        let others = showsEverybodys
        // A question can come over any connection of a chat, before the pen ever comes out.
        var known = Set(settings.choices.keys).union(onPanel.map(\.by)).union(Self.alsoYou)
        if let id = yours()?.id { known.insert(id) }
        var names: [String: String] = [:]
        for actor in cursors.actors {
            let name = ActiveActors.shortName(for: actor.name)
            var aliases = [actor.id, actor.name, name] + (actor.connections ?? [])
            if let session = actor.sessionId { aliases.append(session) }
            if actor.id.hasPrefix(LiveCursors.byChat) { aliases.append(String(actor.id.dropFirst(LiveCursors.byChat.count))) }
            known.formUnion(aliases)
            guard !ActiveActors.isInternalTransportID(actor.name) else { continue }
            for alias in aliases where !alias.isEmpty && names[alias] == nil { names[alias] = name }
        }
        let by = Dictionary(known.map { (CursorSettings.key($0), shows($0)) }, uniquingKeysWith: { first, _ in first }).filter { $0.value != others }
        panel.setMakers(.init(others: others, by: by, people: people.map {
            .init(id: $0.id, name: $0.name, isYou: $0.isYou, face: panel.isInteractive ? picture(of: $0.face) : "", shown: $0.isShown, makers: $0.makers.sorted())
        }, names: names))
    }

    /// While you draw, the bar shows the faces of those whose things are there.
    private func youDraw(_ on: Bool) {
        watch?.cancel()
        faces = [:]
        watch = on ? Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                try? await Task.sleep(for: .seconds(1))
            }
        } : nil
    }

    func picture(of name: String) -> String {
        if let known = faces[name] { return known }
        let picture = ImageRenderer(content: ActorIdentityStack(actorId: name, size: 28, showsLogos: false).environment(\.livingAvatarStatic, true))
        picture.scale = 2
        let png = picture.cgImage.flatMap { NSBitmapImageRep(cgImage: $0).representation(using: .png, properties: [:]) }
        faces[name] = png.map { "data:image/png;base64," + $0.base64EncodedString() } ?? ""
        return faces[name] ?? ""
    }

    private func count() {
        typealias Thing = ScreenLayerHostController.MadeThing
        var things = Dictionary(onPanel.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for one in stickers.stickers { things[one.id] = Thing(id: one.id, by: one.madeBy, kind: "sticker") }
        for one in marks.shown { things[one.id] = Thing(id: one.id, by: one.by, kind: "mark") }
        var made = Dictionary(grouping: things.values) { names(of: $0.by)[0] }
        // A group or a program that is hidden is no somebody.
        for (key, choice) in settings.choices where choice.things == false && made[key] == nil && !CursorSettings.isMany(key) { made[key] = [] }
        let next = made.map { key, things in
            let maker = things.first?.by ?? key, actor = actor(maker), isYou = isYou(maker)
            let name = isYou ? "You" : actor.map { ActiveActors.shortName(for: $0.name) } ?? name(of: maker)
            return Somebody(id: key, name: name, face: isYou ? yours()?.name ?? name : name, isYou: isYou, actor: actor,
                            what: Self.words(for: things.map(\.kind)), isShown: shows(maker), makers: Set(things.map(\.by)))
        }.filter { !going.contains($0.id) || $0.isShown }.sorted { ($0.isYou ? 0 : 1, $0.name, $0.id) < ($1.isYou ? 0 : 1, $1.name, $1.id) }
        if next != people { people = next }
        tellPanel()
    }

    private static let kinds = ["mark": "drawing", "sticker": "sticker", "gif": "sticker", "meme": "sticker", "image": "picture", "note": "note", "markdown": "note"]

    static func words(for kinds: [String]) -> String {
        Dictionary(grouping: kinds) { Self.kinds[$0] ?? "card" }.mapValues(\.count).sorted { ($1.value, $0.key) < ($0.value, $1.key) }
            .map { "\($0.value) \($0.key)\($0.value == 1 ? "" : "s")" }.joined(separator: ", ")
    }
}
