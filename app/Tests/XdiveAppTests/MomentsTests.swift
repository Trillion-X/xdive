import AppKit
import ScreenLookMacChrome
import SwiftUI
import Testing
@testable import MomentStage
import MomentMaker
@testable import XdiveApp
@testable import XdiveClient
@testable import XdiveCore

private let nothing: [Any] = []

/// A stage that writes down what it is asked. One that hangs never gets anything off the screen by itself.
@MainActor final class MadeUpStage: MomentPlayer {
    var host: MomentStage.Host!
    var playing = false
    var hangs = false
    var takes = true
    var asked: [String] = []
    var plays: [(row: [String: Any], with: [String: Any])] = []
    var stoppedAt: Double?
    var kept: [[String: Any]] = []
    var learned: [[String: [String: Any]]] = []

    func learn(_ rows: [String: [String: Any]]) {
        asked.append("learn")
        learned.append(rows)
    }
    func play(_ row: [String: Any], with: [String: Any]) -> Bool {
        asked.append("play \(with["key"] as? String ?? "-")")
        plays.append((row, with))
        if takes { playing = true }
        return takes
    }
    func hear(_ event: [String: Any]) { asked.append("hear \(event["on"] as? String ?? "-")") }
    func fill(key: String, _ blanks: [String: Any]) { asked.append("fill \(key) \(blanks.keys.sorted())") }
    func end(key: String) { asked.append("end \(key)") }
    func stop(key: String) { asked.append("stop \(key)") }
    func stopNow() {
        asked.append("stop")
        stoppedAt = ProcessInfo.processInfo.systemUptime
        if !hangs { playing = false }
    }
    func keep() async -> [[String: Any]] { kept }
    var games: [(row: [String: Any], with: [String: Any])] = []
    var heard: [(message: [String: Any], from: String)] = []
    var left: [String] = []
    func game(_ row: [String: Any], with: [String: Any]) -> Bool {
        asked.append("game \(with["id"] as? String ?? "-")")
        games.append((row, with))
        if takes { playing = true }
        return takes
    }
    func heard(_ message: [String: Any], from: String) { heard.append((message, from)) }
    func left(id: String, name: String) { left.append(name) }
    func sounded(_ piece: Int, after ms: Double) { asked.append("sounded \(piece) after \(ms)") }
}

@MainActor final class MadeUpSounds: MomentSounds {
    var level = 1.0
    var held: [Int: (file: String, from: Double, loud: Double, speed: Double, loops: Bool, round: Double?)] = [:]
    var parts: [Int: (to: Double?, back: Double)] = [:]
    var ids: Set<Int> { Set(held.keys) }
    var paused = Set<Int>()
    func pause(_ id: Int, _ paused: Bool) {
        if paused { self.paused.insert(id) } else { self.paused.remove(id) }
    }
    var latency = 12.0
    var letGoAt: Double?
    func hold(_ id: Int, file: URL, from: Double, to: Double?, back: Double, loud: Double, speed: Double, loops: Bool, round: Double?) -> Bool {
        held[id] = (file.lastPathComponent, from, loud, speed, loops, round)
        parts[id] = (to, back)
        return true
    }
    func letGo(_ id: Int) { held[id] = nil }
    func letGo() {
        held = [:]
        letGoAt = ProcessInfo.processInfo.systemUptime
    }
}

/// The app around the moments: the service answers what the test says, and everything else is written down.
@MainActor final class MadeUpApp {
    let stage = MadeUpStage()
    let sounds = MadeUpSounds()
    var asked: [[String: Any]] = []
    var answer: ([String: Any]) async throws -> [String: Any] = { _ in ["ok": true] }
    var level = 1.0
    var spoken: [String] = []
    var hushed = 0
    var cursorPlays: [String] = []
    /// The app's own cursors, moved too when a test gives them.
    var realCursors: LiveCursors?
    var cursors: [String: CursorSettings.Choice] = [:]
    var numbers: (many: Int, held: Set<Shortcut.Modifier>, press: @MainActor (Int) -> Void)?
    var notes: [String] = []
    var yours: [Bool] = []
    var listed: [String] = []
    var failed: [String] = []
    var askedForFaces: Set<String> = []
    var stagesMade = 0
    var begins = 0
    let busy = BusyMac(rows: BusyMac.Rows(stop: ["stop", "stop it"]))
    /// Seconds since this Mac was touched, and whether Escape is down where macOS doesn't tell.
    var untouched = 0.0
    var hearsKeys = true
    var escapeIsDown = false
    let store: UserDefaults
    private let suite = "ai.xdive.tests.moments.\(UUID().uuidString)"
    private(set) var moments: Moments!

    init() {
        store = UserDefaults(suiteName: suite)!
        moments = make()
    }

    func make() -> Moments {
        var app = Moments.App(
            ask: { [weak self] question, _ in
                guard let self else { throw CancellationError() }
                asked.append(question)
                return try await answer(question)
            },
            stage: { [unowned self] host in
                stagesMade += 1
                stage.host = host
                return stage
            },
            sounds: sounds, busy: busy, remember: store)
        app.level = { [unowned self] in level }
        app.speak = { [unowned self] in spoken.append($0) }
        app.hushWords = { [unowned self] in hushed += 1 }
        app.facts = { ["hour": 14] }
        app.faces = { [unowned self] in
            askedForFaces = $0
            return Dictionary(uniqueKeysWithValues: $0.map { ("face:\($0)", URL(fileURLWithPath: "/faces/\($0).png")) })
        }
        app.cursorPlays = { [unowned self] in
            cursorPlays.append("\($1) \($0)")
            realCursors?.play($0, on: $1)
        }
        app.dressCursors = { [unowned self] in cursors = $0 }
        app.note = { [unowned self] in notes.append($0) }
        app.drawsYours = { [unowned self] in
            yours.append($0)
            realCursors?.yours = $0 ? Moments.you : nil
        }
        app.list = { [unowned self] in listed.append("\($0) | \($1) | \($2 ?? "-")") }
        app.failed = { [unowned self] in failed.append($0) }
        app.begin = { [unowned self] _ in begins += 1 }
        app.shake = .fields(["step": .number(3), "far": .number(30), "turns": .number(4), "within": .number(700), "rest": .number(1000)])
        let moments = Moments(app: app)
        moments.senses.sinceTouched = { [unowned self] in untouched }
        moments.senses.hearsKeys = { [unowned self] in hearsKeys }
        moments.senses.isEscapeDown = { [unowned self] in escapeIsDown }
        moments.isMenu = { _ in true }
        moments.wheel.show = { _ in }
        moments.wheel.take = { [unowned self] in
            numbers = ($0, $1, $2)
            return []
        }
        return moments
    }

    func restart() { moments = make() }

    func forget() { store.removePersistentDomain(forName: suite) }

    /// What the service heard, without the state, as `op` and the field that matters.
    func heard(_ op: String) -> [[String: Any]] { asked.filter { $0["op"] as? String == op } }
    var ops: [String] { asked.compactMap { $0["op"] as? String } }

    func until(_ seconds: Double = 5, _ done: () -> Bool) async -> Bool {
        let end = Date(timeIntervalSinceNow: seconds)
        while !done() {
            if Date() > end { return false }
            try? await Task.sleep(for: .milliseconds(4))
        }
        return true
    }

    /// Long enough for what must not come.
    func quiet() async { try? await Task.sleep(for: .milliseconds(60)) }

    func play(_ key: String, on: String = "tap", keep: Bool = false, _ more: [String: Any] = [:]) {
        let row: [String: Any] = ["id": key, "name": key, "words": key, "do": nothing, "how": ["keep": keep]]
        moments.hear("moment:play", ["run_key": key, "row": row, "event": ["on": on]].merging(more) { $1 })
    }
}

@MainActor func escape(_ at: Double) -> NSEvent {
    NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: at, windowNumber: 0, context: nil,
                     characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: Shortcut.escapeKeyCode)!
}

/// As AppKit calls the app when it quits: from the run loop, not from inside a task.
@MainActor func fromTheLoop(_ work: @escaping @MainActor () -> Void) async {
    await withCheckedContinuation { done in
        CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) {
            MainActor.assumeIsolated { work() }
            done.resume()
        }
        CFRunLoopWakeUp(CFRunLoopGetMain())
    }
}

/// Between the service and the stage. Nothing is seen, heard or taken from the person at the Mac.
@Suite(.serialized) @MainActor struct MomentsTests {
    // MARK: Both ways

    @Test func whatTheServiceSendsReachesTheStage() async {
        let app = MadeUpApp()
        defer { app.forget() }
        app.play("a", ["blanks": ["coin": "picture:🌮"], "boxes": ["coins": 7], "kept": NSNull(), "test": true, "pieces": ["picture:dog": "/tmp/dog.png"],
                       "inside": ["b": ["id": "b"]], "data": ["pictures": ["dog": ["file": "moments-files/dog.png"]], "sounds": ["bark": ["file": "moments-files/bark.mp3", "takes": [["file": "moments-files/bark.mp3", "ms": 900]]]]]])
        #expect(app.stage.asked == ["learn", "play a"], "the page has to know a picture of theirs before it plays")
        let rows = app.stage.learned[0]
        #expect((rows["pictures"]?["dog"] as? [String: Any])?["file"] as? String == "own/moments-files/dog.png")
        #expect(((rows["sounds"]?["bark"] as? [String: Any])?["takes"] as? [[String: Any]])?.first?["file"] as? String == "own/moments-files/bark.mp3")
        app.stage.asked = ["play a"]
        let with = app.stage.plays[0].with
        #expect(with["key"] as? String == "a")
        #expect((with["event"] as? [String: Any])?["on"] as? String == "tap")
        #expect((with["blanks"] as? [String: String]) == ["coin": "picture:🌮"])
        #expect((with["boxes"] as? [String: Int]) == ["coins": 7])
        #expect((with["facts"] as? [String: Int]) == ["hour": 14])
        #expect((with["pieces"] as? [String: String]) == ["picture:dog": "/tmp/dog.png"])
        #expect(with["test"] as? Bool == true)
        #expect((with["inside"] as? [String: Any])?["b"] != nil)
        #expect(with["kept"] == nil, "null is not kept")
        #expect(app.moments.running.map(\.key) == ["a"])

        app.moments.hear("moment:hear", ["event": ["on": "sale"], "run_keys": ["a"]])
        app.moments.hear("moment:fill", ["run_key": "a", "blanks": ["coin": "picture:gem"]])
        app.moments.hear("moment:end", ["run_key": "a"])
        app.moments.hear("moment:stop", ["run_key": "a"])
        #expect(app.stage.asked == ["play a", "hear sale", "fill a [\"coin\"]", "end a", "stop a"])
        #expect(app.moments.running.isEmpty)
        app.moments.hear("moment:words", ["words": "Juno bought a hoodie", "row": "sale"])
        #expect((app.stage.plays.last?.row["do"] as? [[String: Any]])?.first?["text"] as? String == "Juno bought a hoodie")
        app.moments.hear("moment:stop", [:])
        #expect(app.stage.asked.last == "stop")
        await app.quiet()
        #expect(app.heard("moment:ended").isEmpty, "the service that stopped it needs no telling")
    }

    @Test func aPictureOfTheScreenIsOnlyForAMomentThatShowsOne() {
        let app = MadeUpApp()
        defer { app.forget() }
        app.play("a")
        #expect(app.stage.plays.last?.with["pieces"] == nil)
        app.moments.hear("moment:play", ["run_key": "b", "row": ["id": "b", "do": [["play": "live:screen-still", "for": 900], ["play": "face:Juno"]]]])
        let pieces = app.stage.plays.last?.with["pieces"] as? [String: Any]
        #expect(pieces?["live:screen-still"] is MomentPiece && pieces?["face:Juno"] is URL)
    }

    @Test func aMessageWithSomethingMissingDoesNothing() async {
        let app = MadeUpApp()
        defer { app.forget() }
        for type in ["moment:play", "moment:hear", "moment:fill", "moment:end", "moment:words", "moment:made", "moment:unheard-of", "moments"] {
            app.moments.hear(type, [:])
        }
        app.moments.hear("moment:play", ["run_key": "a"])
        app.moments.hear("moment:play", ["row": ["id": "a"]])
        app.moments.hear("moment:play", ["run_key": 7, "row": "a"])
        app.moments.hear("moment:fill", ["run_key": "a"])
        app.moments.hear("moment:hear", ["event": "sale"])
        app.moments.hear("moment:words", ["words": ""])
        #expect(app.stagesMade == 0 && app.moments.running.isEmpty)

        // A row the stage refuses, and an end for one that is gone, must not hold up the service's line.
        app.stage.takes = false
        app.play("refused")
        app.moments.hear("moment:end", ["run_key": "gone"])
        #expect(await app.until { app.heard("moment:ended").count == 2 })
        #expect(app.heard("moment:ended").compactMap { $0["run_key"] as? String } == ["refused", "gone"])
        #expect(app.moments.running.isEmpty)
    }

    @Test func whatTheStageSaysReachesTheService() async {
        let app = MadeUpApp()
        defer { app.forget() }
        app.play("a")
        let told = app.stage.host.told
        told("count", ["row": "a", "boxes": ["coins": 3], "who": "Juno", "keep": true, "test": false, "run": 1_000_001, "key": "a"])
        told("tell", ["word": "game.won", "facts": ["score": 9], "test": true])
        told("ended", ["key": "a", "left": 1])
        told("ended", ["key": "a", "left": 0, "why": "over"])
        told("ended", ["key": "a", "left": 0])
        // Each with something missing.
        for word in ["ended", "tell", "words", "set", "unset", "never-heard"] { told(word, [:]) }
        told("tell", ["facts": ["score": 9]])
        #expect(await app.until { app.heard("moment:ended").count == 1 })
        await app.quiet()
        #expect(app.ops.filter { $0 != "moment:state" } == ["moment:count", "moment:told", "moment:ended"], "in that order, each once")
        let count = app.heard("moment:count")[0]
        #expect(count["row"] as? String == "a" && count["who"] as? String == "Juno" && count["keep"] as? Bool == true && count["run"] == nil)
        let event = app.heard("moment:told")[0]["event"] as? [String: Any]
        #expect(event?["on"] as? String == "game.won" && event?["score"] as? Int == 9 && event?["test"] as? Bool == true)
        #expect(app.heard("moment:ended")[0]["run_key"] as? String == "a")
        #expect(app.notes.isEmpty)
        // A page that never got ready: the person reads why nothing came.
        app.play("b")
        told("ended", ["key": "b", "left": 0, "why": "failed", "words": "It could not be shown. Try it again."])
        #expect(app.notes == ["It could not be shown. Try it again."] && app.moments.running.isEmpty)
    }

    @Test func aMomentGetsTheFacesItShows() throws {
        let app = MadeUpApp()
        defer { app.forget() }
        let row: [String: Any] = [
            "id": "a", "blanks": ["one": ["label": "Who?", "kind": "person", "start": "Ada"], "two": ["label": "And who?", "kind": "person", "start": "Pax"]],
            "do": [["play": "face:{name}"], ["play": "face:{one}"], ["pick": [["do": [["play": "face:{two}"]]]]]], "while": [["when": nothing, "do": [["play": "face:me"], ["play": "picture:face"]]]],
        ]
        app.moments.hear("moment:play", ["run_key": "a", "row": row, "event": ["on": "agent.done", "name": "Juno"], "blanks": ["two": "Mina"]])
        #expect(app.askedForFaces == ["Juno", "Ada", "Mina", "me"])
        #expect((app.stage.plays.last?.with["pieces"] as? [String: URL])?["face:Juno"]?.lastPathComponent == "Juno.png")
        let dancer: [String: Any] = ["id": "b", "blanks": ["who": ["label": "Who dances?", "kind": "face", "start": "face:me"]], "do": [["play": "{who}"]]]
        #expect(MomentFaces.names(in: ["row": dancer]) == ["me"])
        #expect(MomentFaces.names(in: ["row": dancer, "blanks": ["who": "face:Ada"]]) == ["Ada"])
        #expect(MomentFaces.names(in: ["row": dancer, "blanks": ["who": "picture:🤖"]]) == [])
        app.play("without")
        #expect(app.stage.plays.last?.with["pieces"] == nil)

        // Drawn for real, each look once.
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("faces-\(UUID().uuidString)"), faces = MomentFaces(folder: folder)
        defer { try? FileManager.default.removeItem(at: folder) }
        let began = Date()
        let first = faces.pieces(["Juno": "chat:1", "Ada": "chat:2", "me": "chat:1"])
        print("MEASURED three faces for a moment: \(-began.timeIntervalSinceNow * 1000) ms")
        #expect(first.keys.sorted() == ["face:Ada", "face:Juno", "face:me"] && first["face:Juno"] == first["face:me"] && first["face:Juno"] != first["face:Ada"])
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).count == 2)
        let picture = try #require(first["face:Juno"].flatMap { NSImage(contentsOf: $0)?.representations.first })
        #expect(picture.pixelsWide == 320 && picture.pixelsHigh == 320)
        #expect(faces.pieces(["Juno": "chat:1"]) == ["face:Juno": first["face:Juno"]])
    }

    @Test func aNoticeTheyReadIsTold() async {
        let app = MadeUpApp()
        defer { app.forget() }
        app.moments.happened("notice.read")
        #expect(await app.until { app.heard("moment:told").count == 1 })
        #expect((app.heard("moment:told")[0]["event"] as? [String: Any])?["on"] as? String == "notice.read")
    }

    @Test func soundsWordsAndCursorsGoWhereTheyBelong() {
        let app = MadeUpApp()
        defer { app.forget() }
        app.level = 0.5
        app.play("a")
        let host = app.stage.host!
        host.app(["thing": "cursor", "move": "hop", "who": "Juno"])
        host.app(["thing": "cursor", "move": "hop"])
        host.app(["thing": "cursor", "who": "Juno", "back": true])
        host.app(["thing": "view", "move": "shake", "who": "Juno"])
        host.app([:])
        #expect(app.cursorPlays == ["Juno hop"])
        host.say("Well done", nil, 1)
        #expect(app.spoken == ["Well done"])

        func sound(_ piece: Int, _ file: String?) -> MomentSound {
            MomentSound(name: "pop", kind: "sound", file: file.map { URL(fileURLWithPath: $0) }, startsMs: 120, ms: 26_100, loud: 0.4, loop: true,
                        speed: 1.5, piece: piece, run: 1, key: "a")
        }
        host.sound(sound(1, "/tmp/pop.wav"))
        host.sound(sound(2, nil))
        host.sound(sound(3, "/tmp/song.m4a"))
        #expect(app.sounds.held.keys.sorted() == [1, 3])
        let held = app.sounds.held[1]
        #expect(held?.file == "pop.wav" && held?.from == 120 && held?.loud == 0.4 && held?.speed == 1.5 && held?.loops == true && held?.round == 26_100)
        #expect(app.sounds.level == 0.5)
        host.told("set", ["name": "loud", "value": 0.2])
        #expect(abs(app.sounds.level - 0.1) < 1e-9)
        host.told("unset", ["name": "loud"])
        #expect(app.sounds.level == 0.5)
        app.level = 0
        app.moments.levelSounds()
        #expect(app.sounds.level == 0, "the app's mute counts at once")
        host.hush(1)
        #expect(app.sounds.held.keys.sorted() == [3])
        host.hush(nil)
        #expect(app.sounds.held.isEmpty)
    }

    @Test func aPartOfAVideoIsHeardAndItsPictureHearsWhen() throws {
        let app = MadeUpApp()
        defer { app.forget() }
        app.play("a")
        let host = try #require(app.stage.host)
        func sound(_ piece: Int, _ kind: String) -> MomentSound {
            MomentSound(name: "clip", kind: kind, file: URL(fileURLWithPath: "/tmp/clip.wav"), startsMs: 8_000, ms: 13_000, loud: 1, loop: true,
                        speed: 1, piece: piece, run: 1, key: "a", to: 21_000, back: 8_000)
        }
        host.sound(sound(1, "video"))
        host.sound(sound(2, "song"))
        #expect(app.sounds.held[1]?.from == 8_000 && app.sounds.held[1]?.round == 13_000)
        #expect(app.sounds.parts[1]?.to == 21_000 && app.sounds.parts[1]?.back == 8_000)
        #expect(app.stage.asked.filter { $0.hasPrefix("sounded") } == ["sounded 1 after 12.0"], "only a video waits for its sound")
    }

    /// What sends, saves and shares asks this first. A click of an AI carries xDive's own mark.
    @Test func aPressAnAIMadeIsNotTheirs() throws {
        let app = MadeUpApp()
        defer { app.forget() }
        let host = app.moments.host
        for (mark, isTheirs) in [(Xdive.eventTag, false), (0, true)] {
            let press = try #require(CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: .zero, mouseButton: .left))
            press.setIntegerValueField(.eventSourceUserData, value: mark)
            NSApplication.shared.postEvent(try #require(NSEvent(cgEvent: press)), atStart: true)
            _ = NSApplication.shared.nextEvent(matching: .leftMouseUp, until: nil, inMode: .default, dequeue: true)
            #expect(host.isTheirs() == isTheirs)
        }
    }

    @Test func cursorsAreDressedForAsLongAsAMomentWants() throws {
        let app = MadeUpApp()
        defer { app.forget() }
        app.play("a")
        let told = app.stage.host.told
        told("set", ["name": "cursor.size", "value": ["Juno": 3, "group:night": 0.5], "key": "a"])
        told("set", ["name": "cursor.parts", "value": ["face", "name"], "key": "a"])
        #expect(app.cursors["Juno"]?.size == 3 && app.cursors["group:night"]?.size == 0.5 && app.cursors["all"]?.parts == [.face, .name])
        // A later moment wants another size, and when it is over the core says the first one's again.
        told("set", ["name": "cursor.size", "value": 6, "key": "b"])
        #expect(app.cursors["all"]?.size == 6 && app.cursors["Juno"] == nil)
        told("set", ["name": "cursor.size", "value": ["Juno": 3], "key": "a"])
        #expect(app.cursors["all"]?.size == nil && app.cursors["Juno"]?.size == 3)
        told("unset", ["name": "cursor.size", "key": "a"])
        #expect(app.cursors.keys.sorted() == ["all"])
        app.moments.stop()
        #expect(app.cursors.isEmpty, "a stop gives them back at once")

        let screen = CGRect(x: 100, y: 50, width: 1000, height: 500)
        func read(_ name: String, _ value: Any) -> [String: CursorSettings.Choice] { MomentCursors.choices(["cursor." + name: value, "loud": 1], on: screen) }
        #expect(read("place", [0.5, 0.2])["all"]?.place == CGPoint(x: 600, y: 150))
        #expect(read("place", ["Juno": "screen"])["Juno"]?.place == CGPoint(x: 600, y: 300))
        #expect(read("moves", ["finished": "cheer"])["all"]?.moves == ["finished": "cheer"])
        #expect(read("moves", ["Juno": ["finished": "cheer"]])["Juno"]?.moves == ["finished": "cheer"])
        #expect(read("show", "needs-me")["all"]?.show == .needsMe)
        for (name, rubbish) in [("place", "nowhere"), ("place", [1]), ("size", "big"), ("show", 7), ("parts", ["tail"]), ("moves", 3)] as [(String, Any)] {
            #expect(read(name, rubbish).isEmpty, "\(name) \(rubbish)")
        }

        // The real cursors: on top of what the person chose, and theirs again afterwards.
        let state = try sample()
        let settings = CursorSettings(defaults: app.store)
        settings.change("Juno") { $0.size = 1.6 }
        settings.lay(read("size", 6), by: "moments")
        #expect(settings.value(\.size, for: ["juno", "all"]) == 6)
        settings.lift("moments")
        #expect(settings.value(\.size, for: ["juno", "all"]) == 1.6)
        #expect(state.overlay.cursors.settings.value(\.size, for: ["all"]) == nil)
    }

    @Test func thePersonsOwnCursorIsDrawnOnlyWhileAMomentIsAboutThem() {
        let app = MadeUpApp()
        defer { app.forget() }
        app.play("a")
        app.play("b")
        let host = app.stage.host!
        host.app(["thing": "cursor", "move": "hop", "who": "Juno", "key": "a"])
        #expect(app.yours.isEmpty, "that one is about Juno")
        host.app(["thing": "cursor", "move": "hop", "who": "me", "key": "a"])
        host.app(["thing": "cursor", "move": "spin", "who": "me", "key": "b"])
        host.told("set", ["name": "cursor.size", "value": ["me": 3], "key": "b"])
        host.app(["thing": "cursor", "move": "spin", "who": "me", "key": "gone"])
        #expect(app.yours == [true] && app.cursorPlays == ["Juno hop", "me hop", "me spin", "me spin"])
        host.told("ended", ["key": "a", "left": 0])
        #expect(app.yours == [true], "the other one still is")
        host.told("ended", ["key": "b", "left": 0])
        #expect(app.yours == [true, false])
        for way in [{ app.moments.stop() }, { app.moments.hear("moment:stop", ["run_key": "c"]) }] {
            app.moments.hear("moment:stop", [:])
            app.play("c")
            host.app(["thing": "cursor", "move": "hop", "who": "me", "key": "c"])
            way()
            #expect(app.yours.suffix(2) == [true, false])
        }
    }

    @Test func whatWasOnlySaidIsInTheListBehindTheBell() async {
        let app = MadeUpApp()
        defer { app.forget() }
        app.answer = { $0["op"] as? String == "moments_read" ? ["row": ["id": "sale", "name": "Cha-ching", "words": "x", "do": nothing]] : [:] }
        app.moments.hear("moment:words", ["row": "sale", "words": "Juno bought a hoodie."])
        #expect(await app.until { app.listed.count == 1 })
        app.moments.hear("moment:words", ["row": NSNull(), "words": "While you were busy: Coins and Cha-ching (3).", "waited": [["row": "coins"], ["row": "sale"]]])
        #expect(await app.until { app.listed.count == 2 })
        #expect(app.listed == ["Cha-ching | Juno bought a hoodie. | sale", "While you were busy | Coins and Cha-ching (3). | -"])

        let feed = NoticeFeed()
        feed.momentSaid("Cha-ching", "Juno bought a hoodie.", about: "sale")
        feed.momentSaid("While you were busy", "Coins and Cha-ching (3).", about: nil)
        #expect(feed.center.rows.count == 1 && feed.center.rows[0].members.count == 2, "one row for all of it")
        #expect(feed.center.unreadCount == 0, "it calls nobody")
        #expect(NoticeKinds.bundled().look(for: "moment").symbol == "party.popper.fill")
    }

    // MARK: Ready, state, keep

    @Test func aRestartInTheMiddleGivesBackWhatStays() async {
        let app = MadeUpApp()
        defer { app.forget() }
        let pet: [String: Any] = ["type": "moment:play", "run_key": "pet", "row": ["id": "pet", "do": nothing, "how": ["keep": true]], "event": ["on": "tap"], "kept": ["at": 4]]
        app.answer = { $0["op"] as? String == "moment:ready" ? ["play": [pet]] : [:] }
        app.moments.hear("state", [:])
        #expect(await app.until { app.moments.running.count == 1 })
        #expect(app.ops.prefix(2) == ["moment:state", "moment:ready"], "it knows how things are here before it sends anything")
        #expect((app.stage.plays[0].with["kept"] as? [String: Int]) == ["at": 4])
        #expect(app.moments.running[0].stays && app.begins == 1)

        // Only the service started again: what is on the screen goes on, and nothing starts twice.
        app.moments.hear("state", [:])
        #expect(await app.until { app.heard("moment:ready").count == 2 })
        await app.quiet()
        #expect(app.stage.plays.count == 1 && app.begins == 1)

        // The app started again.
        app.stage.playing = false
        app.restart()
        app.moments.hear("state", [:])
        #expect(await app.until { app.moments.running.count == 1 })
        #expect(app.stage.plays.count == 2)

        // The service isn't really there yet: nothing happens, and the next connection asks again.
        app.restart()
        app.answer = { _ in throw URLError(.cannotConnectToHost) }
        app.moments.hear("state", [:])
        await app.quiet()
        #expect(app.moments.running.isEmpty)
        app.answer = { $0["op"] as? String == "moment:ready" ? ["play": [pet]] : [:] }
        app.moments.hear("state", [:])
        #expect(await app.until { app.moments.running.count == 1 })
    }

    @Test func whatStaysIsKeptWhenItChangedAndOnceMoreAtTheEnd() async {
        let app = MadeUpApp()
        defer { app.forget() }
        app.play("pet", keep: true)
        app.play("coins")
        app.stage.kept = [["key": "pet", "kept": ["at": 1]], ["key": "coins", "kept": ["at": 1]], ["key": "pet"], ["kept": 3]]
        await app.moments.keep()
        await app.moments.keep()
        #expect(await app.until { app.heard("moment:keep").count == 1 })
        app.stage.kept = [["key": "pet", "kept": ["at": 2]]]
        await fromTheLoop { app.moments.appCloses() }
        let kept = app.heard("moment:keep")
        #expect(kept.count == 2, "changed once, and nothing for what doesn't stay")
        #expect((kept.last?["kept"] as? [String: Int]) == ["at": 2])

        // A service that never answers holds the closing up for a second at most.
        app.stage.kept = [["key": "pet", "kept": ["at": 3]]]
        app.answer = { _ in
            try await Task.sleep(for: .seconds(30))
            return [:]
        }
        let began = Date()
        await fromTheLoop { app.moments.appCloses() }
        #expect(-began.timeIntervalSinceNow < 1.5)
        // Nothing stays: it closes at once.
        app.moments.stop()
        let again = Date()
        app.moments.appCloses()
        #expect(-again.timeIntervalSinceNow < 0.02)
    }

    @Test func theServiceHearsHowThingsAreOnlyWhenTheyChange() async {
        let app = MadeUpApp()
        defer { app.forget() }
        func states() -> [[String: Any]] { app.heard("moment:state").compactMap { $0["state"] as? [String: Any] } }
        app.busy.set("call", true)
        app.busy.set("call", true)
        app.busy.set("sharing", true)
        app.busy.set("call", false)
        app.busy.set("sharing", false)
        app.moments.surprises = .later
        app.moments.surprises = .later
        #expect(await app.until { states().count == 5 })
        await app.quiet()
        #expect(states().map { $0["busy"] as? [String] ?? ["?"] } == [["call"], ["call", "sharing"], ["sharing"], [], []])
        #expect(states().map { $0["surprises"] as? String } == ["play", "play", "play", "play", "later"])

        // A moment may ask for less for a while, never for more.
        app.play("a")
        app.stage.host.told("set", ["name": "surprises", "value": "words"])
        app.stage.host.told("set", ["name": "surprises", "value": "play"])
        app.moments.surprises = .skip
        #expect(await app.until { states().count == 8 })
        #expect(states().suffix(3).map { $0["surprises"] as? String } == ["words", "later", "skip"])
        app.restart()
        #expect(app.moments.surprises == .skip, "it is remembered")
    }

    @Test func handsOnTheKeysComeFirst() async {
        let app = MadeUpApp()
        defer { app.forget() }
        app.busy.hands = { (0.5, .infinity) }
        app.play("surprise", on: "sale")
        app.play("asked for", on: "tap")
        #expect(app.stage.asked == ["play asked for"], "who taps doesn't wait")
        #expect(app.moments.isOn)
        #expect(await app.until { app.stage.asked.count == 2 }, "typing without end holds it only so long")
        // A password: it is dropped, and the service's line goes on.
        app.busy.hands = { (.infinity, 0.5) }
        app.play("tried", on: "sale", ["test": true])
        #expect(app.stage.asked.last == "play tried", "who tries one doesn't wait either")
        app.stage.asked.removeLast()
        app.play("late", on: "sale")
        #expect(await app.until { app.heard("moment:ended").count == 1 })
        #expect(app.stage.asked.count == 2)
        // Stopped while it waits: it never comes.
        app.busy.hands = { (0.5, .infinity) }
        app.play("stopped", on: "sale")
        app.moments.stop()
        try? await Task.sleep(for: .milliseconds(1_200))
        #expect(!app.stage.asked.contains("play stopped"))
    }

    @Test func aLockedScreenIsEmpty() async {
        let app = MadeUpApp()
        defer { app.forget() }
        let pet: [String: Any] = ["run_key": "pet", "row": ["id": "pet", "do": nothing, "how": ["keep": true]], "event": ["on": "tap"]]
        app.answer = { $0["op"] as? String == "moment:ready" ? ["play": [pet]] : [:] }
        app.play("pet", keep: true)
        app.play("coins")
        app.busy.sleeps("lock", true)
        #expect(app.stage.asked.last == "stop" && !app.moments.isOn)
        #expect(await app.until { app.heard("moment:ended").count == 1 })
        #expect(app.heard("moment:ended")[0]["run_key"] as? String == "coins", "the pet stays the service's")
        app.busy.sleeps("lock", false)
        #expect(await app.until { app.moments.running.map(\.key) == ["pet"] })
    }

    @Test func twoHundredPlaysInAMinute() async {
        let app = MadeUpApp()
        defer { app.forget() }
        app.answer = { _ in
            try await Task.sleep(for: .milliseconds(1))
            return [:]
        }
        let began = ProcessInfo.processInfo.systemUptime
        for n in 0..<200 {
            app.play("run-\(n)")
            if n >= 5 { app.stage.host.told("ended", ["key": "run-\(n - 5)", "left": 0]) }
        }
        let here = (ProcessInfo.processInfo.systemUptime - began) * 1000
        for n in 195..<200 { app.stage.host.told("ended", ["key": "run-\(n)", "left": 0]) }
        #expect(await app.until(10) { app.heard("moment:ended").count == 200 })
        #expect(app.heard("moment:ended").compactMap { $0["run_key"] as? String } == (0..<200).map { "run-\($0)" }, "none lost, none twice, in order")
        #expect(app.moments.running.isEmpty && app.stagesMade == 1)
        app.stage.playing = false
        #expect(!app.moments.isOn)
        print("MEASURED 200 plays took the main thread \(here) ms")
        #expect(here < 200)
    }

    // MARK: Stop

    /// The page hangs, the service hangs, the line of letters is stuck. One key ends it all the same.
    @Test func stopComesFirstWhateverHangs() async {
        let app = MadeUpApp()
        defer { app.forget() }
        app.answer = { _ in
            try await Task.sleep(for: .seconds(30))
            return [:]
        }
        app.stage.hangs = true
        var slowest = 0.0
        for n in 1...20 {
            app.moments.hear("moment:stop", [:])  // As the service says it after each stop.
            app.stage.asked = []
            app.play("coins")
            app.stage.host.say("Hello", nil, 1)
            app.stage.host.sound(MomentSound(name: "pop", kind: "sound", file: URL(fileURLWithPath: "/tmp/pop.wav"), startsMs: 0, loud: 1,
                                             loop: true, speed: 1, piece: n, run: 1, key: "coins"))
            app.stage.host.told("count", ["row": "coins", "boxes": nothing])
            let (asks, hushes) = (app.heard("moments_stop").count, app.hushed)
            let key = ProcessInfo.processInfo.systemUptime
            #expect(app.moments.stops(escape(key)))
            let silent = app.sounds.letGoAt!
            #expect(app.stage.stoppedAt! <= silent, "the picture first, then the sound")
            #expect(app.stage.asked.last == "stop" && app.sounds.held.isEmpty && app.moments.running.isEmpty && app.hushed == hushes + 1)
            slowest = max(slowest, silent - key)
            #expect(app.heard("moments_stop").count == asks, "the service only hears of it afterwards")
            #expect(await app.until { app.heard("moments_stop").count == asks + 1 }, "it doesn't wait behind the stuck letters")
        }
        print("MEASURED from the key to everything told to stop, the slowest of 20: \(slowest * 1000) ms")
        #expect(slowest < 0.05)
    }

    @Test func whatWasOnItsWayWhenTheyStoppedNeverPlays() async {
        let app = MadeUpApp()
        defer { app.forget() }
        app.play("a")
        app.moments.stop()
        app.play("b", on: "sale")
        app.moments.show("Words that were on their way too")
        #expect(app.stage.asked == ["play a", "stop"])
        app.moments.hear("moment:stop", [:])  // The service heard of it. What comes now is new.
        app.play("c")
        #expect(app.stage.asked.last == "play c")
    }

    @Test func everyWayToStopStops() async throws {
        let app = MadeUpApp()
        defer { app.forget() }
        func isStopped(_ way: String, _ stop: () -> Void) {
            app.moments.hear("moment:stop", [:])
            app.play("a")
            #expect(app.moments.isOn)
            stop()
            #expect(!app.moments.isOn && app.stage.asked.last == "stop", "\(way)")
        }
        isStopped("voice") { app.moments.heard(" Stop! ") }
        isStopped("menu") { _ = app.moments.perform(#selector(Moments.stop)) }
        isStopped("service") { app.moments.hear("moment:stop", [:]) }
        isStopped("lock") { app.busy.sleeps("lock", true) }
        app.busy.sleeps("lock", false)
        isStopped("maker") { app.moments.host.stop(nil) }
        isStopped("maker's chip") { app.moments.host.stop("a") }
        app.moments.hear("moment:stop", [:])
        app.play("a")
        app.moments.heard("stop by the shop on the way")
        #expect(app.moments.isOn, "a sentence that only starts with it is no stop")

        // The app's own stop: its shortcut and its button.
        let state = try sample()
        state.moments = app.moments  // Its own would draw on the real screen.
        isStopped("shortcut") { state.stop() }
    }

    @Test func escapeGoesFromTheInsideOut() async {
        let app = MadeUpApp()
        defer { app.forget() }
        #expect(!app.moments.stops(escape(1)), "nothing of ours: the window may have it")
        app.moments.turnMaker()
        app.moments.maker.typed = "coins"
        app.play("a")
        #expect(app.moments.maker.running.map(\.name) == ["a"])
        #expect(app.moments.stops(escape(2)) && !app.moments.isOn && app.moments.maker.running.isEmpty)
        #expect(app.moments.stops(escape(2)), "the same press, seen twice, is one press")
        #expect(app.moments.maker.typed == "coins" && app.moments.makerOpen)
        #expect(app.moments.stops(escape(3)) && app.moments.maker.typed.isEmpty && app.moments.makerOpen)
        #expect(app.moments.stops(escape(4)) && !app.moments.makerOpen)
        #expect(!app.moments.stops(escape(5)))
        // In a window that is no menu, the maker keeps still.
        app.moments.turnMaker()
        app.moments.isMenu = { _ in false }
        #expect(!app.moments.stops(escape(6)) && app.moments.makerOpen)
        app.moments.makerOpen = false
    }

    /// Without Accessibility macOS keeps other apps' keys to itself. One look at the key ends it all the same.
    @Test func escapeStopsAlsoWhereKeysAreNotHeard() async {
        let app = MadeUpApp()
        defer { app.forget() }
        app.hearsKeys = false
        app.escapeIsDown = true
        app.play("a")
        #expect(app.moments.senses.isListening.keys)
        await app.quiet()
        #expect(app.moments.isOn, "one that is held since before was for something else")
        app.escapeIsDown = false
        await app.quiet()
        app.moments.turnMaker()
        app.escapeIsDown = true
        #expect(await app.until { !app.moments.isOn })
        #expect(app.stage.asked.last == "stop" && !app.moments.senses.isListening.keys, "and nobody looks any more")
        #expect(app.moments.stops(escape(ProcessInfo.processInfo.systemUptime)) && app.moments.makerOpen, "the same press, heard a little later, closes nothing more")
        app.moments.makerOpen = false
        // Where they are heard, nobody looks.
        app.hearsKeys = true
        app.moments.hear("moment:stop", [:])
        app.play("b")
        #expect(app.moments.isOn && !app.moments.senses.isListening.keys)
    }

    // MARK: What only the app can see

    @Test func theAppLooksOnlyForWhatAMomentWaitsFor() async {
        let app = MadeUpApp()
        defer { app.forget() }
        func told() -> [String] {
            app.heard("moment:told").compactMap { $0["event"] as? [String: Any] }.map { "\($0["on"] ?? "-") \($0["minutes"] ?? "-")" }
        }
        func isStill(_ seconds: Double) { app.untouched = seconds; app.moments.senses.look() }
        #expect(app.moments.senses.isListening == (false, false, false))
        app.answer = { $0["op"] as? String == "moment:ready" ? ["play": nothing, "awaited": ["idle"]] : [:] }
        app.moments.hear("state", [:])
        #expect(await app.until { app.moments.senses.isListening.clock }, "as the service answers it")
        #expect(!app.moments.senses.isListening.pointer)
        isStill(59)
        isStill(61)
        isStill(62)
        isStill(185)
        isStill(2)
        #expect(await app.until { told().count == 2 })
        await app.quiet()
        #expect(told() == ["idle 1", "idle 3"], "each full minute once, and nobody waits for them to be back")

        app.moments.hear("moments:awaited", ["type": "moments:awaited", "words": ["back"]])
        isStill(400)
        #expect(app.moments.senses.isListening.pointer, "the first move brings them back")
        isStill(1)
        #expect(!app.moments.senses.isListening.pointer)
        #expect(await app.until { told().last == "back 6" })
        #expect(app.heard("moment:told").last?["own"] as? Bool == true, "it is the person at this Mac")
        app.moments.hear("moments:awaited", ["type": "moments:awaited", "words": nothing])
        #expect(app.moments.senses.isListening == (false, false, false))
    }

    @Test func aShakenPointerIsNoOrdinaryOne() async {
        let app = MadeUpApp()
        defer { app.forget() }
        func shakes() -> Int { app.heard("moment:told").filter { ($0["event"] as? [String: Any])?["on"] as? String == "shake" }.count }
        app.moments.senses.awaited = ["shake"]
        #expect(app.moments.senses.isListening == (false, true, false))
        /// To and fro, so far each time and so many times, `each` seconds for one way.
        func moves(_ far: CGFloat, _ times: Int, each: Double, from: Double) {
            for turn in 0..<times {
                for part in 1...5 {
                    let way = far * CGFloat(part) / 5
                    app.moments.senses.moved(to: turn.isMultiple(of: 2) ? way : far - way, at: from + (Double(turn) + Double(part) / 5) * each)
                }
            }
        }
        moves(200, 8, each: 0.4, from: 100)  // Reading along two lines.
        moves(20, 12, each: 0.05, from: 200)  // A hand that trembles.
        await app.quiet()
        #expect(shakes() == 0)
        moves(200, 12, each: 0.1, from: 300)
        #expect(await app.until { shakes() == 1 }, "once, then it rests for a second")
        await app.quiet()
        #expect(shakes() == 1)
        let shipped = Shaken(MomentValue(any: Moments.rows["events"] ?? [:])["shake"]["counts"])
        #expect(shipped != nil, "the player's row says what counts")
        app.moments.senses.awaited = []
    }

    @Test func aShowIsHeardBeforeItMakesEverythingQuiet() async {
        let app = MadeUpApp()
        defer { app.forget() }
        func letters() -> [String] {
            app.asked.compactMap { letter in
                switch letter["op"] as? String {
                case "moment:state": "state \((letter["state"] as? [String: Any])?["busy"] as? [String] ?? [])"
                case "moment:told": "told \((letter["event"] as? [String: Any])?["on"] ?? "-") \((letter["event"] as? [String: Any])?["minutes"] ?? "-")"
                default: nil
                }
            }
        }
        var time = 1000.0
        app.moments.senses.now = { time }
        app.moments.senses.awaited = ["on-air", "off-air"]
        app.busy.set("show", true)  // It was on when xDive came.
        app.moments.senses.begin(show: true)
        app.busy.set("show", false)
        app.busy.set("show", true)
        time += 64 * 60 + 30
        app.busy.set("call", true)
        app.busy.set("show", false)
        #expect(await app.until { letters().count == 8 })
        #expect(letters() == [
            #"state ["show"]"#, "state []", "told off-air -", "told on-air -", #"state ["show"]"#,
            #"state ["call", "show"]"#, #"state ["call"]"#, "told off-air 64",
        ])
        app.moments.senses.awaited = []
        app.busy.set("show", true)
        await app.quiet()
        #expect(letters().count == 9, "nobody waits for it now")
    }

    @Test func whatAMomentWaitsForIsNoQuestion() async {
        let app = MadeUpApp()
        defer { app.forget() }
        app.answer = { ["taken": $0["words"] as? String == "woohoo"] }
        #expect(!(await app.moments.takes(typed: "woohoo")) && app.asked.isEmpty, "nothing waits for words, so nobody is asked")
        app.moments.senses.awaited = ["typed"]
        #expect(await app.moments.takes(typed: "woohoo"))
        #expect(!(await app.moments.takes(typed: "What is the time?")))
        app.answer = { _ in throw CancellationError() }
        #expect(!(await app.moments.takes(typed: "woohoo")), "a service that is gone holds no question back")
    }

    // MARK: The maker and the wheel

    /// The shared host has tests of its own. Here is what this app puts between it and the service.
    @Test func theSharedHostTalksToThisService() async throws {
        let app = MadeUpApp()
        defer { app.forget() }
        let coins: [String: Any] = ["id": "coins", "name": "Coins", "words": "Coins fall", "do": nothing]
        app.answer = { question in
            switch question["op"] as? String {
            case "moments_find" where question["choices"] != nil:
                return ["groups": [["id": "picture", "items": [["id": "dog", "name": "Dog", "value": "picture:dog", "file": "moments-files/dog.png"], ["id": "gem", "value": "picture:gem"]]]]]
            case "moments_find": return ["groups": [["id": "all", "items": [["id": "coins", "name": "Coins", "value": coins]]]]]
            case "moments_read", "moments_change", "moments_make": return ["row": coins, "making": "making-1"]
            case "moments_play": return ["answer": "no", "words": "“Coins” waits its turn."]
            case "moments_piece": return ["id": "bark", "name": "Bark", "value": "sound:bark", "file": "/where/it/is/bark.mp3", "row": ["file": "moments-files/bark.mp3"]]
            default: return [:]
            }
        }
        let host = app.moments.host
        app.play("a")
        let row = try #require(await host.find(.moments("coins")).first?.items.first?.value)
        host.play(row, .now)
        #expect(await app.until { app.notes == ["“Coins” waits its turn."] }, "a press that plays nothing says why")
        #expect(app.heard("moments_play")[0]["id"] as? String == "coins")

        _ = try await host.make("coins that dance", nil)
        #expect(app.asked.last?["wait"] as? Bool == true, "the maker waits for the row")
        _ = try await host.make("slower", row)
        #expect(app.asked.last?["wait"] as? Bool == true && app.asked.last?["keep"] as? Bool == false)
        _ = try await host.keep(.moment(row))
        #expect(app.asked.last?["wait"] == nil && app.asked.last?["op"] as? String == "moments_change")

        // A picture and a sound of their own: the player hears of them as soon as the app does.
        _ = await host.find(.choices(kind: "picture", words: "", row: row, at: "do.0.play"))
        #expect(app.stage.learned.count == 1 && app.stage.learned[0]["pictures"]?.keys.sorted() == ["dog"])
        #expect(try await host.keep(.file(URL(fileURLWithPath: "/tmp/bark.mp3"))).value == .words("sound:bark"))
        #expect((app.stage.learned.last?["sounds"]?["bark"] as? [String: Any])?["file"] as? String == "own/moments-files/bark.mp3")
        let faces = await host.friends?()
        #expect(faces?.isEmpty == true && host.invite != nil, "nobody is here: it says how to invite somebody")

        // From the bell, or from anywhere else: its card.
        app.moments.open("coins")
        #expect(await app.until { app.moments.makerOpen && app.moments.maker.card != nil })
        app.moments.makerOpen = false

        // A no, and a service that isn't there, are sentences.
        app.answer = { _ in throw BrainControlSocketError.serverError("Give the row.") }
        host.play(row, .now)
        #expect(await app.until { app.notes.last == "Give the row." })
        app.answer = { _ in throw URLError(.cannotConnectToHost) }
        host.play(row, .now)
        #expect(await app.until { app.notes.last == "xdive can’t reach its service right now" })
        #expect(await host.find(.moments("")).isEmpty)
        await #expect(throws: (any Error).self) { try await host.make("coins", nil) }
    }

    @Test func theMenuIsNoTallerThanWhatWasFound() async throws {
        let app = MadeUpApp()
        defer { app.forget() }
        var many = 40
        app.answer = { _ in ["groups": [["id": "g", "name": "G", "items": (0..<many).map { ["id": "m\($0)", "name": "m\($0)", "value": ["id": "m\($0)", "do": nothing]] as [String: Any] }]]] }
        func tall() -> CGFloat {
            let host = NSHostingView(rootView: MakerInMenu(maker: app.moments.maker, width: 548, most: 900))
            return host.fittingSize.height
        }
        app.moments.maker.look()
        #expect(await app.until { app.moments.maker.looked })
        let whole = tall()
        app.moments.maker.typed = "money"
        try? await Task.sleep(for: .milliseconds(50))
        #expect(tall() == whole, "as many as fill it")
        many = 1
        app.moments.maker.typed = "gold"
        #expect(await app.until { app.moments.maker.groups.first?.items.count == 1 })
        #expect(tall() < 260 && tall() > 180)
        app.moments.maker.typed = ""
        #expect(tall() == whole)
    }

    @Test func theWheelPlaysWhatThePointerIsOn() async throws {
        let app = MadeUpApp()
        defer { app.forget() }
        let screen = try #require(NSScreen.screens.first).visibleFrame
        var at = CGPoint(x: screen.midX, y: screen.midY)
        app.moments.wheel.pointer = { at }
        app.moments.openWheel()
        #expect(app.moments.wheel.panel == nil, "nobody has a favourite")
        let items = (1...3).map { n in ["id": "m\(n)", "name": "m\(n)", "value": ["id": "m\(n)", "do": nothing], "loved": n != 2] as [String: Any] }
        app.answer = { $0["op"] as? String == "moments_find" ? ["groups": [["id": "g", "items": items.filter { $0["loved"] as? Bool == true }]]] : ["answer": "play"] }
        for _ in 1...5 { app.moments.hear("moments:changed", ["id": "m1"]) }
        #expect(await app.until { app.moments.loved.map(\.id) == ["m1", "m3"] })
        #expect(app.heard("moments_find").count == 1, "many changes at once are one look")

        app.moments.openWheel()
        let panel = try #require(app.moments.wheel.panel)
        #expect(abs(panel.frame.midX - at.x) < 1 && abs(panel.frame.midY - at.y) < 1 && panel.ignoresMouseEvents && !panel.isVisible)
        app.moments.wheel.letGo()
        #expect(app.moments.wheel.panel == nil && app.heard("moments_play").isEmpty, "in the middle nothing happens")
        app.moments.openWheel()
        at.y += 120  // The first one is at the top.
        app.moments.wheel.letGo()
        #expect(await app.until { app.heard("moments_play").count == 1 })
        #expect(app.heard("moments_play")[0]["id"] as? String == "m1")
        let place = (app.heard("moments_play")[0]["event"] as? [String: Any])?["it"] as? [Double]
        #expect(place?.count == 2 && place!.allSatisfy { (0...1).contains($0) })
        // By its number, with what is held for the wheel. Letting go afterwards plays nothing more.
        app.moments.openWheel()
        let numbers = try #require(app.numbers)
        #expect(numbers.many == 2 && numbers.held == CompanionSettings.defaultWheel?.modifiers)
        numbers.press(7)
        #expect(app.moments.wheel.panel != nil, "there is no seventh")
        numbers.press(2)
        #expect(app.moments.wheel.panel == nil)
        app.moments.wheel.letGo()
        #expect(await app.until { app.heard("moments_play").count == 2 })
        #expect(app.heard("moments_play")[1]["id"] as? String == "m3")
        // In a corner all of it stays on the screen, and holding still there chooses nothing.
        at = CGPoint(x: screen.minX + 2, y: screen.minY + 2)
        app.moments.openWheel()
        let corner = try #require(app.moments.wheel.panel).frame
        #expect(corner.midX > screen.minX + 100 && corner.midY > screen.minY + 100)
        app.moments.wheel.letGo()
        await app.quiet()
        #expect(app.heard("moments_play").count == 2)
        app.moments.openWheel()
        app.play("a")
        app.moments.stop()
        #expect(app.moments.wheel.panel == nil)
    }

    @Test func theWheelsShortcutIsSavedLikeTheOthers() throws {
        func read(_ json: String) throws -> CompanionSettings { try JSONDecoder().decode(CompanionSettings.self, from: Data(json.utf8)) }
        let first = try #require(CompanionSettings.defaultWheel)
        #expect(ShortcutRules.conflict(first) == nil)
        #expect(try read("{}").wheel == first, "settings from before it get it")
        var off = CompanionSettings()
        off.wheel = nil
        #expect(try JSONDecoder().decode(CompanionSettings.self, from: JSONEncoder().encode(off)).wheel == nil, "none stays none")
        off.talk = first
        off.wheel = first
        #expect(try JSONDecoder().decode(CompanionSettings.self, from: JSONEncoder().encode(off)).wheel == nil, "talk needs it more")
    }

    // MARK: What this Mac is busy with

    @Test func recordingComesFromTheMacAndIgnoresOurOwnInput() {
        let busy = BusyMac(rows: .init(calls: ["phone."]))
        var changes = 0
        busy.changed = { changes += 1 }
        var inputs: [(pid: Int32, bundle: String)] = []
        var capturesAudio = false
        var looks = 0
        busy.activity = { looks += 1; return (inputs, capturesAudio) }
        #expect(looks == 0 && busy.words.isEmpty)
        inputs = [(ProcessInfo.processInfo.processIdentifier, "phone.own")]
        busy.sample()
        #expect(busy.words.isEmpty)
        inputs.append((345, "unlisted.recorder"))
        busy.sample()
        #expect(busy.words == ["recording"])
        inputs.append((346, "phone.call"))
        busy.sample()
        #expect(busy.words == ["call", "recording"])
        inputs = []
        capturesAudio = true
        busy.sample()
        #expect(busy.words == ["recording"])
        capturesAudio = false
        busy.sample()
        #expect(busy.words.isEmpty && changes == 4)
    }

    @Test func onlyThePersonsClipOpensItsCard() async throws {
        let app = MadeUpApp()
        let file = Moments.ownFiles.appendingPathComponent("moments-files/c1.mp4").path
        app.answer = { question in
            guard question["op"] as? String == "moments_read" || question["id"] != nil else { return ["ok": true, "groups": []] }
            return ["ok": true, "id": "clip", "row": ["id": "clip", "name": "Clip, 12:52 PM", "do": [["play": "video:clip"]]]]
        }
        let data: [String: Any] = ["videos": ["clip": ["words": "Clip", "file": "moments-files/c1.mp4", "takes": [["file": "moments-files/c1.wav"]]]]]
        app.moments.hear("moment:clipped", ["id": "clip", "row": ["name": "Clip, 12:52 PM"], "by_ai": true, "data": data])
        #expect(app.listed.isEmpty && app.moments.own["videos"] == nil)
        #expect(!app.moments.makerOpen, "an AI takes nobody's screen")
        app.moments.hear("moment:clipped", ["id": "clip", "row": ["name": "Clip, 12:52 PM"], "by_ai": false, "data": data])
        #expect((app.moments.own["videos"]?["clip"] as? [String: Any])?["file"] as? String == "own/moments-files/c1.mp4", "\(file)")
        #expect(await app.until { app.moments.makerOpen && app.moments.maker.card != nil })
        #expect(!app.asked.contains { $0["op"] as? String == "moments_send" }, "nothing is sent by itself")

        app.moments.hear("moment:clip-failed", ["words": "Your recorder isn’t open.", "open": ["words": "Open recorder", "address": "http://127.0.0.1:8790"]])
        app.moments.hear("moment:clip-failed", ["words": "That is no clip."])
        #expect(app.failed == ["Your recorder isn’t open.", "That is no clip."])
    }

    @Test func theShippedRowsCanBeRead() {
        let rows = BusyMac.shippedRows()
        #expect(!rows.calls.isEmpty && !rows.passwords.isEmpty && rows.stop.contains("stop"))
    }

    private func sample() throws -> AppState {
        _ = NSApplication.shared
        let suite = "ai.xdive.tests.moments-state"
        let store = try #require(UserDefaults(suiteName: suite))
        store.removePersistentDomain(forName: suite)
        let state = AppState(store: store)
        state.keyIsSaved = { _ in true }
        return state
    }
}

@Suite(.serialized) @MainActor struct FunMendsTests {
    @Test func theFirstUseReadsOneCatalogForEveryPickerAndPage() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let built = folder.appendingPathComponent("built-stored-bytes")
        let file = built.appendingPathComponent("data.json")
        try FileManager.default.createDirectory(at: built, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let first = MomentTables(files: folder)
        let data = Data(#"{"sounds":{"bell":{"takes":[{"file":"tone.wav","starts_ms":72}]}},"askers":{"bell":{}}}"#.utf8)
        try data.write(to: file)
        try Data().write(to: folder.appendingPathComponent("tone.wav"))
        #expect(first.sound("sound:bell")?.startsMs == 72)
        try Data("{}".utf8).write(to: file, options: .atomic)
        #expect(MomentTables(files: folder).sound("sound:bell")?.startsMs == 72)
        #expect(OwnFiles(root: folder).askers() == ["bell"])
    }

    @Test func anIdleConnectionDoesNotAskForTheCatalog() async {
        let app = MadeUpApp()
        defer { app.forget() }
        app.answer = { _ in ["idle": true, "play": nothing] }
        app.moments.hear("state", [:])
        #expect(await app.until { app.begins == 1 })
        try? await Task.sleep(for: .milliseconds(350))
        #expect(!app.ops.contains("moments_find"))
    }

    @Test func aCallSilencesSoundsAndSpeechButNotThePicture() throws {
        let app = MadeUpApp()
        defer { app.forget() }
        app.busy.set("call", true)
        app.play("a", on: "sale")
        let host = try #require(app.stage.host)
        let sound = MomentSound(name: "chime", kind: "sound", file: URL(fileURLWithPath: "/chime.wav"), startsMs: 0,
                                ms: 500, loud: 1, loop: false, speed: 1, piece: 1, run: 1, key: "a")
        host.sound(sound)
        host.say("Words", nil, 1)
        #expect(app.stage.plays.count == 1)
        #expect(app.sounds.held.isEmpty && app.spoken.isEmpty)
        app.busy.set("call", false)
        host.sound(sound)
        #expect(app.sounds.held[1] != nil)
    }

    @Test func recordingOnlyAllowsAPressOrTheChosenMoment() throws {
        let app = MadeUpApp()
        defer { app.forget() }
        app.busy.set("recording", true)
        app.play("one", on: "sale")
        app.play("two", on: "sale", ["row": ["id": "two", "how": ["quiet": "play"]] as [String: Any]])
        app.play("three", ["pressed": true])
        let host = try #require(app.stage.host)
        for (piece, key) in ["one", "two", "three"].enumerated() {
            host.sound(MomentSound(name: key, kind: "sound", file: URL(fileURLWithPath: "/chime.wav"), startsMs: 0,
                                  ms: 500, loud: 1, loop: false, speed: 1, piece: piece, run: 1, key: key))
        }
        #expect(app.sounds.held.keys.sorted() == [1, 2])
    }

    @Test func aSoundChoiceWaitsForAPress() async {
        let app = MadeUpApp()
        defer { app.forget() }
        var host = app.moments.host
        var plays = 0
        host.read = { _ in [MomentWord("Chime", at: "do.0.play", kind: "sound")] }
        host.play = { _, how in if how == .softly { plays += 1 } }
        let card = MomentCardModel(row: .fields([:]), host: host)
        #expect(await app.until { !card.sentence.isEmpty })
        card.toggle("do.0.play")
        let item = MomentItem(id: "chime", name: "Chime", value: .words("sound:chime"))
        card.rest(on: item)
        #expect(plays == 0)
        card.take(item)
        #expect(plays == 1)
        card.close()
    }

    @Test func givesKeysBackAsTheModifierGoesDown() throws {
        for flag in [NSEvent.ModifierFlags.command, .control] {
            let panel = MomentPanel(frame: .zero)
            panel.mayBeKey = true
            panel.onKey = { _ in panel.mayBeKey = false }
            let event = try #require(NSEvent.keyEvent(with: .flagsChanged, location: .zero, modifierFlags: flag, timestamp: 1,
                                                      windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
                                                      isARepeat: false, keyCode: flag == .command ? 55 : 59))
            panel.sendEvent(event)
            #expect(!panel.mayBeKey)
            panel.onKey = nil
        }
    }

    @Test func alreadyPlayingSoundsPauseAndComeBackAtTheSamePlace() throws {
        let app = MadeUpApp()
        defer { app.forget() }
        var around = app.moments.app
        var talking = false
        var quiet = false
        around.talking = { talking }
        around.quiet = { quiet }
        let moments = Moments(app: around)
        moments.hear("moment:play", ["run_key": "game", "row": ["id": "game"]])
        let host = try #require(app.stage.host)
        let file = URL(fileURLWithPath: "/one.m4a")
        let song = MomentSong(id: "one", name: "One", words: "", file: file, startsMs: 200, ms: 20_000)
        #expect(moments.songs.play(song))
        let sound = MomentSound(name: "one", kind: "song", file: file, startsMs: 0, ms: 2500, loud: 1, loop: true, speed: 1, piece: 8, run: 1, key: "game")
        host.sound(sound)
        talking = true
        moments.levelSounds()
        #expect(app.sounds.paused == [-2, 8])
        app.busy.set("call", true)
        talking = false
        moments.levelSounds()
        #expect(app.sounds.paused == [-2, 8])
        app.busy.set("call", false)
        #expect(app.sounds.paused.isEmpty && app.sounds.held.count == 2)
        quiet = true
        moments.levelSounds()
        #expect(app.sounds.paused == [-2, 8], "a song started earlier does not override quiet hours")
        host.say("No", nil, 1)
        #expect(app.spoken.isEmpty)
        moments.hear("moment:play", ["run_key": "press", "row": ["id": "press"], "pressed": true])
        var tapped = sound
        tapped.key = "press"
        tapped.piece = 9
        host.sound(tapped)
        #expect(app.sounds.held[9] != nil && !app.sounds.paused.contains(9))
        moments.hear("moment:stop", [:])
    }

    @Test func namesDescribeTheResult() {
        let look: MomentMakerLook = MacLook.current.rows()
        #expect(look.videos.kinds.map(\.name) == ["Video", "Upright film", "Film with a see-through background"])
        #expect(Surprises.words.name == "Text only")
    }
}
