import AVFoundation
import AppKit
import Combine
import MomentMaker
import MomentStage
import ScreenLookMacChrome
import XdiveClient
import XdiveCore

/// What is asked of a stage. `MomentStage` draws; a test brings one of its own.
@MainActor protocol MomentPlayer: AnyObject {
    var playing: Bool { get }
    func learn(_ rows: [String: [String: Any]])
    func play(_ row: [String: Any], with: [String: Any]) -> Bool
    func hear(_ event: [String: Any])
    func fill(key: String, _ blanks: [String: Any])
    func end(key: String)
    func stop(key: String)
    func stopNow()
    func keep() async -> [[String: Any]]
    func game(_ row: [String: Any], with: [String: Any]) -> Bool
    func heard(_ message: [String: Any], from: String)
    func left(id: String, name: String)
    /// The sound of a video is heard from `ms` from now on.
    func sounded(_ piece: Int, after ms: Double)
}

extension MomentPlayer {
    func sounded(_ piece: Int, after ms: Double) {}
}

extension MomentStage: MomentPlayer {
    func stopNow() { stop() }
}

/// The sounds of moments. The shared player's held sounds; a test writes them down.
@MainActor protocol MomentSounds: AnyObject {
    var level: Double { get set }
    var ids: Set<Int> { get }
    /// How long until what is started now is heard, in ms.
    var latency: Double { get }
    func hold(_ id: Int, file: URL, from: Double, to: Double?, back: Double, loud: Double, speed: Double, loops: Bool, round: Double?) -> Bool
    func setLoud(_ id: Int, loud: Double)
    func pause(_ id: Int, _ paused: Bool)
    func letGo(_ id: Int)
    func letGo()
}

extension MomentSounds {
    var latency: Double { 0 }
    func setLoud(_ id: Int, loud: Double) {}
    func pause(_ id: Int, _ paused: Bool) {}
}

extension HeldSounds: MomentSounds {}

/// What happens to moments nobody tapped. The words are the shelf's (`settings.json`, `surprises`), the mildest first.
enum Surprises: String, CaseIterable {
    case play, later, words, skip

    var name: String { self == .skip ? "Never" : self == .words ? "Text only" : rawValue.capitalized }

    static func stricter(_ one: Surprises, _ other: Surprises) -> Surprises {
        allCases.firstIndex(of: one)! < allCases.firstIndex(of: other)! ? other : one
    }
}

/// Between xDive's service, which decides what plays when, and the stage, which draws it. It decides nothing itself,
/// except that a stop comes first, whatever else is going on.
@MainActor final class Moments: NSObject, ObservableObject {
    /// The app around it, as closures, so that a test can answer instead.
    @MainActor struct App {
        /// One question to the service, and how many seconds it may take.
        var ask: (_ question: [String: Any], _ seconds: Double) async throws -> [String: Any]
        /// Made when something plays for the first time. Nil: this app has no player inside.
        var stage: (MomentStage.Host) -> (any MomentPlayer)?
        /// The stills and sounds of the player, for the maker.
        var tables: MomentTables?
        var sounds: any MomentSounds
        /// The app's level for sound effects, 0 while they are muted.
        var level: () -> Double = { 1 }
        var quiet: () -> Bool = { false }
        var talking: () -> Bool = { false }
        var speak: (String) -> Void = { _ in }
        var hushWords: () -> Void = {}
        /// Somebody's cursor makes a motion once.
        var cursorPlays: (_ motion: String, _ who: String) -> Void = { _, _ in }
        /// Whether the person's own pointer gets a cursor: only while a moment is about them.
        var drawsYours: (Bool) -> Void = { _ in }
        /// How moments want the cursors, on top of what the person chose. Nobody in it: as they were.
        var dressCursors: ([String: CursorSettings.Choice]) -> Void = { _ in }
        /// The facts of `facts.json` this app knows.
        var facts: () -> [String: Any] = { [:] }
        /// The faces of these, and of whoever else may turn up in a moment that shows faces: `face:Juno` and a picture.
        var faces: (_ names: Set<String>) -> [String: URL] = { _ in [:] }
        /// What a screen shows now, as a JPEG. Nil: it may not be taken.
        var still: (CGDirectDisplayID) async -> Data? = { _ in nil }
        var busy = BusyMac()
        /// What counts as a shaken pointer, a row of the player.
        var shake: MomentValue?
        var remember: UserDefaults
        /// The menu draws itself anew.
        var redraw: () -> Void = {}
        /// One line at the menu's lower edge, for a few seconds.
        var note: (String) -> Void = { _ in }
        /// A quiet row in the list behind the bell, with the moment it opens.
        var list: (_ title: String, _ words: String, _ id: String?) -> Void = { _, _, _ in }
        /// Where videos they save go.
        var movies = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask)[0].appendingPathComponent("xDive")
        var failed: (String) -> Void = { _ in }
        var openMenu: () -> Void = {}
        /// Copies a link that gets somebody into the room.
        var invite: () async -> Void = {}
        /// Opens the Add AI sheet so someone alone can bring an AI into the room in one press.
        var addAI: () -> Void = {}
        /// True when a friend is in the room or an AI is here to play along.
        var hasCompany: () -> Bool = { false }
        /// The service answered for the first time: from now on this Mac is listened to.
        var begin: (Moments) -> Void = { _ in }
    }

    struct Running: Equatable {
        var key: String
        var row: MomentValue
        /// It is there again after a restart. A test never is.
        var stays: Bool
        var origin = Origin()
    }

    let app: App
    let senses: MomentSenses
    /// Oldest first. The maker shows them as a chip.
    @Published private(set) var running: [Running] = [] {
        didSet {
            guard running != oldValue else { return }
            aboutYou.formIntersection(running.map(\.key))
            showRunning()
        }
    }
    @Published var surprises: Surprises {
        didSet { app.remember.set(surprises.rawValue, forKey: "moments.surprises"); tellState() }
    }
    /// The maker is under the menu's header, in place of the menu.
    var makerOpen = false {
        didSet {
            guard makerOpen != oldValue else { return }
            if makerOpen { app.tables?.prepare() } else { companyNeeded = nil }
            settle()
            app.redraw()
        }
    }
    /// Name of a multiplayer game started while alone; shows one-press Invite / Play with an AI actions in the Fun view.
    @Published var companyNeeded: String?

    // The maker, songs and the wheel (MomentsInTheMenu.swift, MomentSongs.swift).
    var madeMaker: MomentMakerModel?
    lazy var keeper = makeKeeper()
    lazy var songs: MomentSongPlayer = MomentSongPlayer(
        sounds: app.sounds,
        levelSounds: { [weak self] in self?.levelSounds() },
        mayPlay: { [weak self] in self?.mayStartSong() == true },
        onChanged: { [weak self] in
            guard let self else { return }
            held[MomentSongPlayer.pieceID] = songs.isPlaying ? press() : nil
            settle()
            app.redraw()
        },
        loadSongs: { [weak self] in MomentSongPlayer.catalog(rows: Self.rows, tables: self?.app.tables) }
    )
    var loved: [MomentItem] = []
    var needsFavorites = false
    var changing: Task<Void, Never>?
    var follows: Set<AnyCancellable> = []
    let wheel = WheelPanel()
    lazy var friends = MomentFriends(self)

    private(set) var stage: (any MomentPlayer)?
    private var begun = false
    private var speech: Origin?
    private var held: [Int: Origin] = [:]
    private weak var preview: ClipStripModel?
    private var previewOrigin = Origin()
    private var sampling: Timer?
    var dictating = false { didSet { levelSounds() } }
    /// The person's own pictures and sounds, which the player doesn't have.
    private(set) var own: [String: [String: Any]] = [:]
    /// Which of the running ones move the person's own cursor.
    private var aboutYou: Set<String> = [] { didSet { if aboutYou.isEmpty != oldValue.isEmpty { app.drawsYours(!aboutYou.isEmpty) } } }
    private var asked: [String: Any] = [:]  // What running moments set: `loud`, `surprises`.
    private var waiting: [(message: [String: Any], since: Double)] = []
    private var stops = 0
    /// After a stop, what the service sent before it heard of it is not played any more.
    private var deaf = false
    private var letters: [[String: Any]] = []
    private var sender: Task<Void, Never>?
    private var toldState: NSDictionary?
    private var toldKept: [String: NSObject] = [:]
    private var keeping: Timer?
    private var monitors: [Any] = []
    private var escaped: TimeInterval = -1

    init(app: App) {
        self.app = app
        senses = MomentSenses(shake: app.shake ?? MomentValue(any: Self.rows["events"] ?? [:])["shake"]["counts"])
        surprises = app.remember.string(forKey: "moments.surprises").flatMap(Surprises.init) ?? .play
        super.init()
        app.busy.changed = { [weak self] in self?.busyChanged() }
        app.busy.locked = { [weak self] locked in self?.locked(locked) }
        senses.tell = { [weak self] in self?.tell("moment:told", ["event": $0, "own": true]) }
        senses.escape = { [weak self] in
            self?.escaped = ProcessInfo.processInfo.systemUptime
            self?.stop()
        }
    }

    // MARK: - From the service

    /// Every message of the activity socket passes by here. `state` is the first one of each connection.
    nonisolated static func hear(_ type: String, _ message: [String: Any], in state: AppState) {
        guard type.hasPrefix("moment") || type == "state", Thread.isMainThread else { return }
        MainActor.assumeIsolated { state.moments.hear(type, message) }
    }

    func hear(_ type: String, _ message: [String: Any]) {
        let key = message["run_key"] as? String
        switch type {
        case "state": connected()
        case "moment:play": play(message)
        case "moment:hear": if let event = message["event"] as? [String: Any] { stage?.hear(event) }
        case "moment:fill":
            if let key, let blanks = message["blanks"] as? [String: Any] { stage?.fill(key: key, blanks) }
        case "moment:end":
            guard let key else { return }
            // One that is not there any more has no goodbye, and the line must not wait for it.
            if running.contains(where: { $0.key == key }), stage != nil { stage?.end(key: key) } else { over(key) }
        case "moment:stop":
            guard let key else {
                deaf = false
                return halt()
            }
            stage?.stop(key: key)
            waiting.removeAll { $0.message["run_key"] as? String == key }
            running.removeAll { $0.key == key }
            settle()
        case "moment:words": if let words = message["words"] as? String, !words.isEmpty { said(words, by: message["row"] as? String) }
        case "moment:clipped", "moment:clip-failed": hearClip(type, message)
        case "moments:changed": changed()
        case "moments:awaited": senses.awaited = Set(message["words"] as? [String] ?? [])
        default: friends.hear(type, message)
        }
    }

    /// The service is there, for the first time or again. It learns how things are here, and gives back what stays.
    private func connected() {
        Task {
            tellState(always: true)
            friends.tellWhoIsHere()
            await sent()
            guard let ready = try? await app.ask(["op": "moment:ready"], 4), let play = ready["play"] as? [[String: Any]] else { return }
            senses.awaited = Set(ready["awaited"] as? [String] ?? [])
            if !begun {
                app.begin(self)
                senses.begin(show: app.busy.words.contains("show"))
            }
            begun = true
            needsFavorites = ready["idle"] as? Bool == true
            if !needsFavorites { changed() }
            for message in play where !running.contains(where: { $0.key == message["run_key"] as? String }) { self.play(message) }
        }
    }

    private func play(_ message: [String: Any], since: Double? = nil) {
        guard !deaf, let key = message["run_key"] as? String, let row = message["row"] as? [String: Any] else { return }
        let now = ProcessInfo.processInfo.systemUptime
        // Hands on the keys, or a password: one look, now that a moment nobody tapped wants to start. A test was asked for, and
        // a friend's was said yes to.
        if (message["event"] as? [String: Any])?["on"] as? String != "tap", message["test"] as? Bool != true, message["pressed"] as? Bool != true, let patience = app.busy.hands() {
            guard now - (since ?? now) < patience.drop else { return over(key) }
            if now - (since ?? now) < patience.wait {
                waiting.append((message, since ?? now))
                if waiting.count == 1 { lookAgain() }
                return settle()
            }
        }
        // How many AIs work here, or wait for an answer, is not for a friend's moment to show.
        var with: [String: Any] = ["key": key, "facts": message["from"] is [String: Any] ? [:] : app.facts()]
        for name in ["event", "blanks", "boxes", "kept", "test", "by", "pieces", "inside", "most_ms"] {
            if let value = message[name], !(value is NSNull) { with[name] = value }
        }
        let rows = message["data"] as? [String: [String: Any]] ?? [:], isFriends = message["from"] is [String: Any]
        let shown = isFriends ? [] : MomentFaces.names(in: message)
        if !shown.isEmpty { with["pieces"] = (with["pieces"] as? [String: Any] ?? [:]).merging(app.faces(shown)) { own, _ in own } }
        // Taken when the page asks for it, so a picture of the screen is only made for a moment that really shows one.
        if "\(message)".contains(Self.still) {
            let still = [Self.still: MomentPiece(type: "image/jpeg", make: app.still)]
            with["pieces"] = (with["pieces"] as? [String: Any] ?? [:]).merging(still) { own, _ in own }
        }
        if !rows.isEmpty, !isFriends { learn(rows) }
        app.busy.sample()
        let stage = makeStage()
        // What came along from a friend is for this stage only, never one of the person's own.
        if !rows.isEmpty, isFriends { stage?.learn(rows) }
        guard stage?.play(row, with: with) == true else { return over(key) }
        if !running.contains(where: { $0.key == key }) {
            let value = MomentValue(any: row)
            var origin = message["pressed"] as? Bool == true && !isFriends ? press() : Origin()
            if !isFriends, value["how"]["quiet"].words == "play" { origin.recording = true }
            running.append(Running(key: key, row: value, stays: value["how"]["keep"] == .yes(true) && message["test"] as? Bool != true, origin: origin))
        }
        friends.began(key, message["from"] as? [String: Any])
        settle()
    }

    /// The service says that a game begins: it is on the stage until it ends or somebody stops it.
    func begin(game message: [String: Any]) {
        guard let id = message["id"] as? String else { return }
        friends.begins(id, players: message["players"] as? [String: String] ?? [:])
        // Not over a prompt for a password or a payment. Such a prompt on a screen is the stage's to see.
        guard !deaf, app.busy.hands()?.wait != .infinity, let row = message["row"] as? [String: Any], let stage = makeStage() else { return over(id) }
        var with: [String: Any] = [:]
        for name in ["id", "me", "from", "people", "blanks", "pieces"] {
            if let value = message[name], !(value is NSNull) { with[name] = value }
        }
        // Pictures that came along are for the stage only, never among the person's own.
        if let rows = message["data"] as? [String: [String: Any]], !rows.isEmpty { stage.learn(rows) }
        guard stage.game(row, with: with) else { return over(id) }
        if !running.contains(where: { $0.key == id }) { running.append(Running(key: id, row: MomentValue(any: row), stays: false)) }
        friends.began(id, message["with"] as? [String: Any])
        settle()
    }

    private func lookAgain() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self else { return }
            let held = waiting
            waiting = []
            held.forEach { self.play($0.message, since: $0.since) }
            settle()
        }
    }

    /// The person's own pieces. The service writes a file as it lies in its folder, the player and its tables as `own/…`.
    func learn(_ rows: [String: [String: Any]]) {
        func asOwn(_ value: Any) -> Any {
            if let list = value as? [Any] { return list.map(asOwn) }
            guard var row = value as? [String: Any] else { return value }
            if let file = row["file"] as? String, !file.hasPrefix("own/") { row["file"] = "own/" + file }
            if let takes = row["takes"] { row["takes"] = asOwn(takes) }
            return row
        }
        let theirs = rows.mapValues { $0.mapValues(asOwn) }
        for (table, more) in theirs { own[table, default: [:]].merge(more) { _, new in new } }
        stage?.learn(theirs)
        app.tables?.learn(theirs)
    }

    /// A moment that may only be told now, or all that waited while the person was busy: on the screen, and behind the bell.
    private func said(_ words: String, by id: String?) {
        show(words)
        Task {
            if let id {
                app.list((try? await keeper.moment(id))?.name ?? id, words, id)
            } else {
                let parts = words.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                app.list(parts.first ?? words, parts.count > 1 ? parts[1] : "", nil)
            }
        }
    }

    /// Only the sentence, where the call or the show allows no more. The stage shows it too, so a stop takes it away.
    func show(_ words: String) {
        guard !deaf, !words.isEmpty else { return }
        let line: [String: Any] = ["text": words, "for": 5000, "with": ["look": "subtitle", "place": "bottom"]]
        _ = makeStage()?.play(["id": "words", "name": "Words", "words": words, "do": [line]], with: [:])
        settle()
    }

    // MARK: - From the stage

    func makeStage() -> (any MomentPlayer)? {
        if let stage { return stage }
        stage = app.stage(MomentStage.Host(
            sound: { [weak self] in self?.sound($0) },
            hush: { [weak self] in self?.hush($0) },
            say: { [weak self] words, _, loud, key in
                guard let self, loud > 0 else { return }
                let origin = self.origin(of: key)
                guard allows(origin), app.level() > 0 else { return }
                speech = origin
                app.speak(words)
            },
            app: { [weak self] in
                guard let self, $0["thing"] as? String == "cursor", let motion = $0["move"] as? String, let who = $0["who"] as? String else { return }
                if who == Self.you { isAboutYou($0) }
                app.cursorPlays(motion, who)
            },
            told: { [weak self] in self?.told($0, $1) },
            send: { [weak self] in self?.friends.say($0, lane: $1, to: $2) }))
        // xDive's own clicks pass through the stage's windows, except where a thing takes them.
        (stage as? MomentStage)?.onWindows = { [weak self] through, takingClicks in
            for (number, ignores) in through { OwnWindows.set(number, ignoresMouseEvents: ignores) }
            OwnWindows.setTakingClicks(takingClicks, source: "moments")
            self?.settle()
        }
        if !own.isEmpty { stage?.learn(own) }
        return stage
    }

    /// What the player calls the person at this Mac.
    static let you = "me"
    /// The screen as it is right now, standing still: a piece this app hands to the player (`live:screen-still`).
    static let still = "live:screen-still"

    private func isAboutYou(_ said: [String: Any]) {
        if let key = said["key"] as? String, running.contains(where: { $0.key == key }) { aboutYou.insert(key) }
    }

    /// The living pictures of the maker need the real one.
    var pictures: MomentStage? { makeStage() as? MomentStage }

    // A press can override a restriction already in effect, never one that begins later.
    struct Origin: Equatable {
        var quiet = false
        var recording = false
    }

    private var recording: Bool { !app.busy.words.isDisjoint(with: ["recording", "show"]) }

    private func press() -> Origin { Origin(quiet: app.quiet(), recording: recording) }

    private func origin(of key: String?) -> Origin {
        running.first { $0.key == key }?.origin ?? Origin()
    }

    private func allows(_ origin: Origin) -> Bool {
        !app.talking() && !dictating && !app.busy.words.contains("call")
            && (!app.quiet() || origin.quiet) && (!recording || origin.recording)
    }

    private func mayStartSong() -> Bool {
        guard !InjectedInput.pressed() else { return false }
        app.busy.sample()
        let allowed = allows(press())
        if !allowed { settle() }
        return allowed
    }

    func preview(_ strip: ClipStripModel) {
        if strip.isPlaying {
            app.busy.sample()
            previewOrigin = InjectedInput.pressed() ? Origin() : press()
            preview = strip
            levelSounds()
        } else if preview === strip {
            preview = nil
        }
        settle()
    }

    func playSoftly(_ word: String?) {
        guard let word, let sound = app.tables?.sound(word) else {
            hush(-1)
            return settle()
        }
        app.busy.sample()
        let origin = press()
        levelSounds()
        if allows(origin), app.sounds.hold(-1, file: sound.file, from: sound.startsMs, to: nil, back: 0, loud: 1 / 3, speed: 1, loops: false, round: nil) {
            held[-1] = origin
        }
        settle()
    }

    private func sound(_ sound: MomentSound) {
        let origin = self.origin(of: sound.key)
        guard let file = sound.file, allows(origin) else {
            if sound.kind == "video" { stage?.sounded(sound.piece, after: 0) }
            return
        }
        levelSounds()
        let started = app.sounds.hold(
            sound.piece, file: file, from: sound.startsMs, to: sound.to, back: sound.back, loud: sound.loud, speed: sound.speed, loops: sound.loop, round: sound.ms)
        if started { held[sound.piece] = origin }
        if sound.kind == "video" { stage?.sounded(sound.piece, after: started ? app.sounds.latency : 0) }
    }

    private func hush(_ piece: Int?) {
        if let piece {
            held[piece] = nil
            app.sounds.letGo(piece)
        } else {
            held.removeAll()
            app.sounds.letGo()
        }
    }

    func levelSounds() {
        app.sounds.level = app.level() * ((asked["loud"] as? NSNumber)?.doubleValue ?? 1)
        for (piece, origin) in held { app.sounds.pause(piece, !allows(origin)) }
        if let preview { preview.player.volume = allows(previewOrigin) ? Float(app.sounds.level) : 0 }
        if let speech, !allows(speech) || app.sounds.level <= 0 {
            self.speech = nil
            app.hushWords()
        }
    }

    private var needsSound: Bool { !running.isEmpty || songs.isPlaying || !held.isEmpty || preview != nil }

    private func watchSound(_ active: Bool) {
        if !active {
            sampling?.invalidate()
            sampling = nil
            app.busy.stopSampling()
        } else if sampling == nil {
            app.busy.sample()
            levelSounds()
            let timer = Timer(timeInterval: 0.2, repeats: true) { [weak self] timer in
                MainActor.assumeIsolated {
                    guard let self else { return timer.invalidate() }
                    let ids = self.app.sounds.ids
                    self.held = self.held.filter { ids.contains($0.key) }
                    guard self.needsSound else { return self.watchSound(false) }
                    self.app.busy.sample()
                    self.levelSounds()
                }
            }
            sampling = timer
            RunLoop.main.add(timer, forMode: .common)
        }
    }

    private func told(_ word: String, _ body: [String: Any]) {
        switch word {
        case "ended":
            guard let key = body["key"] as? String, (body["left"] as? NSNumber)?.intValue ?? 0 == 0,
                  running.contains(where: { $0.key == key }) else { return }
            over(key, done: body["why"] as? String == "done")
            if body["why"] as? String == "failed", let words = body["words"] as? String { app.note(words) }
        case "count": tell("moment:count", body.filter { ["row", "boxes", "who", "keep", "test"].contains($0.key) })
        case "tell":
            guard let on = body["word"] as? String else { return }
            if on == "clip.wanted" {
                guard let key = body["key"] as? String,
                      running.contains(where: { $0.key == key && $0.row["id"].words == "clip-the-last" }) else { return }
            }
            var event = body["facts"] as? [String: Any] ?? [:]
            event["on"] = on
            if body["test"] as? Bool == true { event["test"] = true }
            tell("moment:told", ["event": event])
        case "words":
            guard let words = body["words"] as? String, !words.isEmpty else { return }
            NSAccessibility.post(element: NSApplication.shared, notification: .announcementRequested, userInfo: [.announcement: words])
        case "set", "unset":
            guard let name = body["name"] as? String else { return }
            asked[name] = word == "set" ? body["value"] : nil
            if name == "loud" { levelSounds() }
            // The core says again what an earlier moment wants when a later one is over, so what it said last is what holds.
            if name.hasPrefix("cursor."), word == "set", (body["value"] as? [String: Any])?[Self.you] != nil { isAboutYou(body) }
            if name.hasPrefix("cursor.") { app.dressCursors(MomentCursors.choices(asked)) }
            if name == "surprises" { tellState() }
        default: break
        }
    }

    /// Something the person did in the app itself. A moment may wait for it.
    func happened(_ on: String) { tell("moment:told", ["event": ["on": on]]) }

    /// What they typed to their AIs. When a moment waits for exactly that it plays, and no AI is asked.
    func takes(typed words: String) async -> Bool {
        guard !senses.awaited.isDisjoint(with: ["typed", "said"]) else { return false }
        return (try? await app.ask(["op": "moment:typed", "words": words], 1))?["taken"] as? Bool == true
    }

    /// What starts a show is heard before the show makes everything quiet, and what ends it after that.
    private func busyChanged() {
        levelSounds()
        let isOnAir = app.busy.words.contains("show")
        if isOnAir { senses.show(true) }
        tellState()
        if !isOnAir { senses.show(false) }
    }

    func over(_ key: String, done: Bool = false) {
        running.removeAll { $0.key == key }
        waiting.removeAll { $0.message["run_key"] as? String == key }
        // The others in a game hear of it when it was stopped. One that ran to its end ends by itself on every computer.
        tell("moment:ended", key == friends.game?.id ? ["run_key": key, "stopped": !done] : ["run_key": key])
        settle()
    }

    // MARK: - Stop

    /// Everything, at once: first what is seen and heard, then the service hears of it. It doesn't wait in the line of
    /// letters, which may be stuck.
    @objc func stop() {
        halt()
        stops += 1
        deaf = true
        Task { [nth = stops] in
            _ = try? await app.ask(["op": "moments_stop"], 4)
            // It says `moment:stop` too, behind everything it sent before. If that never comes, this is enough.
            try? await Task.sleep(for: .seconds(2))
            if nth == stops { deaf = false }
        }
        tellState()
    }

    /// The app's own stop, by its shortcut or its button, ends moments too.
    nonisolated static func appStops(_ state: AppState) {
        if Thread.isMainThread { MainActor.assumeIsolated { state.moments.stop() } }
    }

    /// "Stop", said out loud while something plays.
    func heard(_ words: String) {
        guard isOn else { return }
        let said = words.lowercased().trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        if app.busy.rows.stop.contains(said) { stop() }
    }

    /// Escape in one of xDive's own windows goes from the inside out: what plays, then one thing after the other in the
    /// maker, then the maker. False: there was nothing of ours, so the window may have it.
    func stops(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown, event.keyCode == Shortcut.escapeKeyCode else { return false }
        if isOn {
            stop()
        } else if abs(event.timestamp - escaped) < 0.15 {
            // The same press can come twice: from two windows, or seen by a look at the key. It doesn't close the maker too.
            return true
        } else if wheel.friend != nil {
            closeWheel()
        } else if !(isMenu(event.window) && leaveMaker()) {
            return false
        }
        escaped = event.timestamp
        return true
    }

    /// Whether the maker can be in this window. A test has windows of its own.
    var isMenu: (NSWindow?) -> Bool = { $0 is PopoverPanel || $0 is CommandBoxPanel }

    var isOn: Bool { stage?.playing == true || !running.isEmpty || !waiting.isEmpty || songs.isPlaying }

    /// What came from one friend, at once.
    func take(away keys: [String]) {
        keys.forEach { stage?.stop(key: $0) }
        waiting.removeAll { keys.contains($0.message["run_key"] as? String ?? "") }
        running.removeAll { keys.contains($0.key) }
        settle()
    }

    private func halt() {
        stage?.stopNow()
        preview?.stop()
        songs.stop()
        companyNeeded = nil
        wheel.close()
        // A stage that hangs may forget one, so the sounds are not left to it.
        hush(nil)
        if speech != nil { app.hushWords() }
        speech = nil
        waiting = []
        running = []
        asked = [:]
        app.dressCursors([:])
        toldKept = [:]
        levelSounds()
        settle()
    }

    /// Nothing plays behind a locked screen. What stays is there again afterwards.
    private func locked(_ locked: Bool) {
        guard locked else { return connected() }
        let gone = running.filter { !$0.stays }.map(\.key) + waiting.compactMap { $0.message["run_key"] as? String }
        halt()
        gone.forEach { over($0) }
    }

    // MARK: - Only while something is on

    /// Turns on what is needed while something plays or the maker is open, and off when not.
    func settle() {
        friends.runs(running.map(\.key))
        senses.watchEscape(isOn)
        watchSound(needsSound)
        let listens = isOn || makerOpen || wheel.friend != nil
        if listens, monitors.isEmpty {
            // Other apps' keys come to the first one, which can only listen, so the app in front gets its Escape too.
            monitors = [
                NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
                    guard event.keyCode == Shortcut.escapeKeyCode,
                          event.cgEvent?.getIntegerValueField(.eventSourceUserData) != Xdive.eventTag else { return }
                    MainActor.assumeIsolated { if self?.isOn == true { self?.stop() } else { self?.closeWheel() } }
                },
                NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                    MainActor.assumeIsolated { self?.stops(event) == true } ? nil : event
                },
            ].compactMap { $0 }
        } else if !listens, !monitors.isEmpty {
            monitors.forEach(NSEvent.removeMonitor)
            monitors = []
        }
        let stays = running.contains(where: \.stays)
        if stays, keeping == nil {
            keeping = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { _ = Task { await self?.keep() } }
            }
        } else if !stays {
            keeping?.invalidate()
            keeping = nil
        }
    }

    /// What stays, as it stands now, when that changed.
    func keep() async {
        for entry in await stage?.keep() ?? [] {
            guard let key = entry["key"] as? String, let kept = entry["kept"] as? NSObject,
                  running.contains(where: { $0.key == key && $0.stays }), toldKept[key] != kept else { continue }
            toldKept[key] = kept
            tell("moment:keep", ["run_key": key, "kept": kept])
        }
    }

    /// The app closes: once more, and not longer than a second. When a task quits the app nothing can answer meanwhile, and
    /// what was kept up to ten seconds ago counts.
    func appCloses() {
        songs.stop()
        guard running.contains(where: \.stays) else { return }
        var done = false
        Task {
            await keep()
            await sent()
            done = true
        }
        let end = Date(timeIntervalSinceNow: 1)
        while !done, Date() < end { RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01)) }
    }

    // MARK: - To the service

    /// How things are here, when that changed.
    private func tellState(always: Bool = false) {
        let mode = (asked["surprises"] as? String).flatMap(Surprises.init) ?? .play
        let state: NSDictionary = [
            "busy": app.busy.words.sorted(), "calm": app.busy.calm, "surprises": Surprises.stricter(surprises, mode).rawValue,
        ]
        guard always || state != toldState else { return }
        toldState = state
        tell("moment:state", ["state": state])
    }

    /// One plain sentence when someone alone starts a game made for two or more; nil when solo play is supported or company is here.
    static func companyNote(for row: MomentValue, hasCompany: Bool) -> String? {
        guard !hasCompany, row["who"] == .words("together") else { return nil }
        let minPeople = row["people"].list.first?.number.map(Int.init) ?? 1
        guard minPeople >= 2 else { return nil }
        let name = row["name"].words ?? row["id"].words ?? "This game"
        return "\(name) needs a friend or an AI to play along."
    }

    /// One after the other, in the order they were said.
    func tell(_ op: String, _ fields: [String: Any] = [:]) {
        letters.append(fields.merging(["op": op]) { _, op in op })
        // Nobody answers for a long time: the oldest news is worth the least.
        if letters.count > 500 { letters.removeFirst() }
        guard sender == nil else { return }
        sender = Task {
            while !letters.isEmpty {
                let letter = letters.removeFirst()
                do {
                    _ = try await app.ask(letter, 4)
                } catch BrainControlSocketError.serverError {
                    // It heard, and had a reason. Saying it again changes nothing.
                } catch {
                    _ = try? await app.ask(letter, 4)
                }
            }
            sender = nil
        }
    }

    private func sent() async { await sender?.value }
}
