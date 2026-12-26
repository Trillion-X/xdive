import AppKit
import SwiftUI
@testable import MomentMaker
@testable import ScreenLookMacChrome

/// A host with made-up rows, so the maker can be tried and looked at without a service or a player. The choices are the
/// real words of play-moments when that folder is there.
@MainActor
final class MadeUpHost {
    var groups: [MomentGroup] = MadeUp.shelf
    var played: [(MomentValue, MomentPlay)] = []
    var stopped: [String?] = []
    var kept: [MomentKeep] = []
    var sent: [String] = []
    var people = MadeUp.friends
    var makes: (String, MomentValue?) async throws -> MomentValue = { _, row in row ?? MadeUp.tacos }
    /// Whether what is sent goes out.
    var goesOut: (MomentFriend) async -> Bool = { _ in true }
    var invited = 0
    /// How long `put` takes, by the value that is put in.
    var slowly: [MomentValue: UInt64] = [:]
    var listens = true
    /// Whether the card says how the moment looks in a list.
    var hasHead = false
    /// What makes a video of a moment. Nil: none is offered.
    var films: ((MomentValue, MomentVideo, @escaping (Double) -> Void) async throws -> URL)?
    /// Whether there is anybody to send to at all.
    var hasFriends = true
    var noted: [String] = []
    /// In place of the made-up sentence.
    var says: [MomentWord]?
    /// What is switched on, by id.
    var on: Set<String> = []
    /// Whether the host says how a row stands.
    var hasStanding = true
    /// What was thrown away (false) and brought back (true).
    var forgot: [Bool] = []
    /// Everything that is asked fails.
    var refuses = false

    struct No: Error {}

    var host: MomentMakerHost {
        let hears: () async -> String? = { "fill my screen with balloons" }
        return MomentMakerHost(
            find: { [self] search in
                switch search {
                case .moments(let words): return find(words)
                case .choices(let kind, let words, _, _): return MadeUp.choices(kind, words)
                }
            },
            read: { [self] in says ?? MadeUp.sentence($0) },
            put: { [self] row, at, value in
                if let wait = slowly[value] { try await Task.sleep(nanoseconds: wait) }
                guard at != "refused" else { throw No() }
                return MadeUp.put(row, at.split(separator: ".").map(String.init), value)
            },
            make: { [self] words, row in try await makes(words, row) },
            play: { [self] in played.append(($0, $1)) },
            stop: { [self] in stopped.append($0) },
            keep: { [self] what in
                guard !refuses else { throw No() }
                kept.append(what)
                switch what {
                case .love(let row, _): return MomentItem(moment: row)
                case .moment(let row): return hold(row)
                case .on(let row, let isOn):
                    var item = MomentItem(moment: row)
                    item.asks = isOn ? MadeUp.asks(row) : nil
                    guard item.asks == nil else { return item }
                    if isOn { _ = hold(row) }
                    if isOn { on.insert(item.id) } else { on.remove(item.id) }
                    return stood(item)
                case .file(let url): return MomentItem(id: "mine", name: "Mine", value: .words("picture:\(url.deletingPathExtension().lastPathComponent)"))
                case .picture: return MomentItem(id: "copied", name: "Copied", value: .words("picture:copied"))
                }
            },
            send: { [self] _, friend in
                sent.append(friend.id)
                return await goesOut(friend)
            },
            friends: hasFriends ? { [self] in people } : nil,
            invite: { [self] in invited += 1 },
            view: { AnyView(MadeUpPicture(what: $0)) },
            listen: listens ? hears : nil,
            head: hasHead ? { MadeUp.head($0) } : nil,
            stands: hasStanding ? { [self] in stands($0) } : nil,
            forget: { [self] _, isBack in
                guard !refuses else { throw No() }
                forgot.append(isBack)
            },
            film: films,
            note: { [self] in noted.append($0) }
        )
    }

    private func stood(_ item: MomentItem) -> MomentItem {
        var item = item
        (item.comes, item.on) = (MadeUp.comes(item.value), on.contains(item.id))
        return item
    }

    /// It is kept as it is here. One of their own that waits for something is on by itself.
    private func hold(_ row: MomentValue) -> MomentItem {
        let item = MomentItem(moment: row)
        if let group = groups.firstIndex(where: { $0.items.contains { $0.id == item.id } }), let at = groups[group].items.firstIndex(where: { $0.id == item.id }) {
            groups[group].items[at].value = row
        } else if !groups.isEmpty {
            groups[0].items.insert(item, at: 0)
            if MadeUp.comes(row) != nil { on.insert(item.id) }
        }
        return stood(item)
    }

    private func stands(_ row: MomentValue) -> MomentStanding {
        let id = row["id"].words ?? ""
        let group = groups.first { $0.items.contains { $0.id == id } }
        let item = group?.items.first { $0.id == id }
        return MomentStanding(comes: MadeUp.comes(row), on: on.contains(id), isKept: item?.value == row, asks: MadeUp.asks(row), leaves: group?.id == "yours" ? .nothing : nil)
    }

    private func find(_ words: String) -> [MomentGroup] {
        let words = words.lowercased().split(separator: " ")
        let groups = groups.map { group in
            var group = group
            group.items = group.items.map(stood)
            return group
        }
        guard !words.isEmpty else { return groups }
        return groups.map { group in
            var group = group
            group.items = group.items.filter { item in words.contains { word in "\(item.name) \(item.words)".lowercased().contains(word) } }
            return group
        }
    }
}

enum MadeUp {
    static let tools: URL = {
        var folder = URL(fileURLWithPath: #filePath)
        for _ in 0..<6 { folder.deleteLastPathComponent() }
        return folder
    }()

    static func look() throws -> MacLook {
        let data = tools.appendingPathComponent("screen-look/read-data")
        return try MacLook.load(palette: data.appendingPathComponent("screen-look-palette.json"), rows: data.appendingPathComponent("mac-look"))
    }

    static func row(_ id: String, _ name: String, _ words: String, _ pictures: [(String, Int, Double)], _ colour: String, sound: String = "sound:pop") -> MomentValue {
        .fields([
            "id": .words(id), "name": .words(name), "words": .words(words), "icon": .words("picture:\(pictures[0].0)"), "colour": .words(colour), "where": .words("screen"), "who": .words("me"),
            "when": .list([.fields(["on": .words("tap")])]),
            "do": .list([.fields(["play": .words(sound)])] + pictures.map { picture, many, size in
                .fields(["play": .words("picture:\(picture)"), "for": .number(4000), "with": .fields(["many": .number(Double(many)), "size": .number(size), "material": .words("gold")])])
            }),
        ])
    }

    static let coins = row("gold-rain", "Gold rain", "Gold coins rain over your screen.", [("gold-coin", 60, 0.08)], "#2E7D5B", sound: "sound:cash-register")
    static let tacos = row("taco-storm", "Taco storm", "Tacos rain over your screen.", [("🌮", 40, 0.12)], "#F97316")

    /// The same one, but it waits for something.
    static func waiting(_ row: MomentValue, for event: String, _ more: [String: MomentValue] = [:]) -> MomentValue {
        guard case .fields(let fields) = row else { return row }
        return .fields(fields.merging(["when": .list([.fields(["on": .words(event)])])]) { $1 }.merging(more) { $1 })
    }

    static let sale = waiting(row("cha-ching", "Cha-ching", "Coins for every sale.", [("gold-coin", 30, 0.1)], "#D9A441"), for: "sale")
    /// It has to know whose birthday, and nobody has said it.
    static let birthday = waiting(row("cake", "Cake", "A cake for somebody.", [("🎂", 1, 0.4)], "#EC4899"), for: "birthday", ["blanks": .fields(["who": .fields(["label": .words("Whose birthday?")])])])

    static func comes(_ row: MomentValue) -> String? {
        let event = row["when"].list.compactMap { $0["on"].words }.first { $0 != "tap" }
        return event.map { ["sale": "When somebody buys something", "birthday": "When it’s somebody’s birthday", "work.done": "When an AI finishes a job"][$0] ?? "When it happens" }
    }

    /// The first word it has to know and doesn't.
    static func asks(_ row: MomentValue) -> String? {
        guard case .fields(let blanks) = row["blanks"] else { return nil }
        return blanks.keys.sorted().first { blanks[$0]!["start"] == MomentValue.none }.map { "blanks.\($0).start" }
    }

    static let shelf: [MomentGroup] = {
        func items(_ rows: [MomentValue], loved: Bool = false) -> [MomentItem] { rows.map { MomentItem(moment: $0, loved: loved) } }
        return [
            MomentGroup(id: "yours", name: "Yours", items: items([
                coins,
                row("birthday-mia", "Happy birthday, Mia", "Cake and balloons for Mia.", [("🎈", 7, 0.14), ("🎂", 1, 0.4)], "#EC4899"),
                row("coffee", "Coffee first", "A cup of coffee tips over.", [("coffee-mug", 1, 0.42)], "#8B5E3C"),
            ], loved: true)),
            MomentGroup(id: "today", name: "Today", items: items([
                row("snow-day", "Snow day", "It snows until you shake the pointer.", [("❄️", 26, 0.07), ("⛄", 1, 0.36)], "#38BDF8"),
                row("jingle", "Jingle", "Bells ring and the tree lights up.", [("🎄", 1, 0.5), ("✨", 9, 0.08)], "#16A34A"),
                row("sleigh", "There he goes", "A sleigh crosses the sky.", [("🎅", 1, 0.36), ("🎁", 6, 0.1)], "#2B2F5B"),
                row("presents", "Open it", "A present shakes, and then it opens.", [("🎁", 1, 0.5)], "#FF1D1D"),
            ])),
            MomentGroup(id: "party", name: "Party", items: items([
                row("confetti", "Confetti", "Confetti from both sides.", [("🎉", 1, 0.4), ("confetti", 18, 0.06)], "#7C4DFF"),
                row("disco", "Disco", "A mirror ball, and the lights go round.", [("🪩", 1, 0.5)], "#EC4899"),
                row("mariachi", "Mariachi", "A band walks across your screen.", [("sombrero", 3, 0.24)], "#D9A441"),
                row("jackpot", "Jackpot", "Three sevens, and the coins pour out.", [("gold-coin", 16, 0.12), ("trophy", 1, 0.42)], "#FF1D1D"),
                row("ducks", "Duck parade", "Ducks walk over your windows.", [("rubber-duck", 5, 0.16)], "#38BDF8"),
            ])),
            MomentGroup(id: "calm", name: "Calm", items: items([
                row("night", "Night mode", "Everything is softer until morning.", [("🌙", 1, 0.4)], "#2B2F5B"),
                row("candle", "Candle", "One small light that moves.", [("candle", 1, 0.46)], "#8B5E3C"),
            ]), folded: true),
        ]
    }()

    @MainActor static let friends = [
        MomentFriend(id: "sam", name: "Sam", faces: ["sam"], says: "Sam is asked once."),
        MomentFriend(id: "mia", name: "Mia", faces: ["mia"], says: "It plays on Mia’s screen at once."),
        MomentFriend(id: "studio", name: "Studio", faces: ["ada", "juno", "pax"], says: "Everybody in Studio sees it. Three people."),
        MomentFriend(id: "ada", name: "Ada", faces: ["ada"], says: "Ada is asked once."),
        MomentFriend(id: "bartholomew", name: "Bartholomew-Alexander", faces: ["bartholomew"], says: "Bartholomew-Alexander is asked once."),
    ]

    // MARK: The sentence, and changing it

    static func head(_ row: MomentValue) -> [MomentWord] {
        [
            MomentWord(name(row["icon"].words ?? ""), at: "icon", kind: "icon", value: row["icon"]), MomentWord(" "),
            MomentWord(row["name"].words ?? "", at: "name", kind: "words", value: row["name"]), MomentWord(" in "),
            MomentWord(row["group"].words ?? "Yours", at: "group", kind: "group", value: row["group"]), MomentWord(", "),
            MomentWord(row["colour"].words ?? "", at: "colour", kind: "colour", value: row["colour"]),
        ]
    }

    static func sentence(_ row: MomentValue) -> [MomentWord] {
        let steps = row["do"].list
        guard steps.count > 1 else { return [MomentWord(row["words"].words ?? "")] }
        let event = row["when"].list.first ?? .none
        var words = [MomentWord("When ")]
        words.append(MomentWord(["tap": "I tap it", "said": "I say", "work.done": "an AI finishes"][event["on"].words ?? ""] ?? "it happens", at: "when.0", kind: "event", value: .words(event["on"].words ?? "")))
        if let said = event["if"]["words"].words {
            words += [MomentWord(" "), MomentWord("“\(said)”", at: "when.0.if.words", kind: "words", value: .words(said))]
        }
        if case .fields(let who) = row["blanks"]["who"] {
            words += [MomentWord(" for "), MomentWord(who["start"]?.words ?? "somebody I pick", at: "blanks.who.start", kind: "person", value: who["start"] ?? .none)]
        }
        for (index, step) in steps.enumerated().dropFirst() {
            let play = step["play"].words ?? ""
            let many = step["with"]["many"].number ?? 1
            words += [
                MomentWord(index == 1 ? ", rain " : ", then "), MomentWord(name(play), at: "do.\(index).play", kind: "picture", value: .words(play)),
                MomentWord(", "), MomentWord(many < 2 ? "just one" : many < 20 ? "a few" : "lots of them", at: "do.\(index).with.many", kind: "how-many", value: .number(many), least: 1, most: 400),
            ]
        }
        let material = steps[1]["with"]["material"].words
        if let material { words += [MomentWord(", made of "), MomentWord(name(material), at: "do.1.with.material", kind: "material", value: .words(material), mayGo: true)] }
        words += [
            MomentWord(", with a "), MomentWord(name(steps[0]["play"].words ?? ""), at: "do.0.play", kind: "sound", value: steps[0]["play"]),
            MomentWord(", for "), MomentWord("\(Int((steps[1]["for"].number ?? 4000) / 1000)) seconds", at: "do.1.for", kind: "how-long", value: steps[1]["for"], least: 1000, most: 60000),
            MomentWord(", over "), MomentWord(row["where"].words == "screen" ? "my whole screen" : name(row["where"].words ?? ""), at: "where", kind: "place", value: row["where"]),
            MomentWord("."),
        ]
        return words
    }

    static func name(_ value: String) -> String {
        let name = String(value.split(separator: ":").last ?? "")
        return ["gold-coin": "gold coins", "cash-register": "ka-ching"][name] ?? name.replacingOccurrences(of: "-", with: " ")
    }

    static func put(_ row: MomentValue, _ path: [String], _ value: MomentValue) -> MomentValue {
        guard let step = path.first else { return value }
        let rest = Array(path.dropFirst())
        switch row {
        case .list(var list):
            if step == "+" { return .list(list + [value]) }
            guard let index = Int(step), list.indices.contains(index) else { return row }
            // An event chosen by its word brings what it needs with it, as the core does.
            if rest.isEmpty, case .words(let event) = value {
                list[index] = .fields(event == "said" ? ["on": value, "if": .fields(["words": .words("party time")])] : ["on": value])
            } else {
                list[index] = put(list[index], rest, value)
            }
            return .list(list)
        case .fields(var fields):
            fields[step] = rest.isEmpty && value == .none ? nil : put(fields[step] ?? .fields([:]), rest, value)
            return .fields(fields)
        default: return rest.isEmpty ? value : row
        }
    }

    // MARK: The choices, from the words of play-moments

    static func words(_ file: String) -> [String: [String: Any]] {
        let url = tools.appendingPathComponent("play-moments/read-data/\(file).json")
        guard let data = try? Data(contentsOf: url), let all = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return all["rows"] as? [String: [String: Any]] ?? [:]
    }

    static func choices(_ kind: String, _ search: String) -> [MomentGroup] {
        func items(_ file: String, _ prefix: String = "", named byWords: Bool = false) -> [MomentItem] {
            words(file).sorted { $0.key < $1.key }.map { id, row in
                let says = row["words"] as? String ?? ""
                let name = byWords ? says : id.replacingOccurrences(of: "-", with: " ").capitalizedFirst
                return MomentItem(id: id, name: name, words: says, value: .words(prefix + id), box: row["box"] as? [Double])
            }
        }
        var groups: [MomentGroup]
        switch kind {
        case "group":
            groups = [MomentGroup(id: "g", name: "", items: (["Yours", "Today", "Party", "Calm"] + (search.isEmpty ? [] : [search])).map { MomentItem(id: $0, name: $0, value: .words($0)) })]
        case "picture", "icon":
            groups = [MomentGroup(id: "ours", name: "Ours", items: items("pieces/pictures", "picture:"))]
        case "sound": groups = [MomentGroup(id: "s", name: "", items: items("pieces/sounds", "sound:"))]
        case "material": groups = [MomentGroup(id: "m", name: "", items: items("materials"))]
        case "event":
            groups = [MomentGroup(id: "e", name: "", items: [("tap", "I tap it"), ("said", "I say …"), ("work.done", "An AI finishes"), ("sale", "Somebody buys something"), ("time", "Every Friday at five"), ("birthday", "It is a birthday"), ("joined", "Someone comes"), ("message", "A message comes"), ("goal.hit", "A goal is reached"), ("back", "I come back")].map { MomentItem(id: $0.0, name: $0.1, value: .words($0.0)) })]
        case "place":
            let places = items("places", named: true)
            groups = [MomentGroup(id: "p", name: "", items: places.filter { $0.id == "screen" } + places.filter { $0.id != "screen" })]
        // A name that is typed is a person too.
        case "person": return [MomentGroup(id: "w", name: "", items: (["Me", "Juno", "Pax"].filter { search.isEmpty || $0.localizedCaseInsensitiveContains(search) } + (search.isEmpty ? [] : [search])).map { MomentItem(id: $0, name: $0, value: .words($0)) })]
        case "step": groups = [MomentGroup(id: "t", name: "", items: shelf.flatMap(\.items))]
        default: groups = []
        }
        guard !search.isEmpty else { return groups }
        return groups.map { group in
            var group = group
            group.items = group.items.filter { "\($0.name) \($0.words)".localizedCaseInsensitiveContains(search) }
            return group
        }
    }

    // MARK: The real moments of play-moments

    static func still(_ kind: String, _ id: String) -> Image? {
        // A moment that says which picture stands for it has that picture's still. An emoji's file is named by its code points.
        let word = kind == "moment" ? packs.lazy.flatMap(\.items).first { $0.id == id }?.value["still"].words : nil
        let (folder, name) = word.map { ("picture", $0.replacingOccurrences(of: "picture:", with: "")) } ?? (kind, id)
        let file = name.unicodeScalars.allSatisfy(\.isASCII) ? name : name.unicodeScalars.map { String($0.value, radix: 16) }.joined(separator: "-")
        return load("\(folder)/\(file)", tools.appendingPathComponent("play-moments/built-stored-bytes/stills/\(folder)/\(file).webp"))
    }

    static let packs: [MomentGroup] = {
        let folder = tools.appendingPathComponent("play-moments/read-data/packs")
        let files = ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []).filter { $0.pathExtension == "json" }
        return files.sorted { $0.path < $1.path }.compactMap { file in
            guard let data = try? Data(contentsOf: file) else { return nil }
            let pack = MomentValue(any: try? JSONSerialization.jsonObject(with: data))
            guard case .fields(let rows) = pack["rows"] else { return nil }
            let items = rows.sorted { $0.key < $1.key }.map { id, row -> MomentItem in
                guard case .fields(var fields) = row else { return MomentItem(id: id, name: id, value: row) }
                fields["id"] = .words(id)
                return MomentItem(moment: .fields(fields))
            }
            return MomentGroup(id: file.lastPathComponent, name: pack["name"].words ?? file.deletingPathExtension().lastPathComponent, items: items)
        }
    }()

    /// What the core says for a row, from its own list of sentences. Words in [brackets] can be tapped.
    static func realSentence(_ name: String) -> [MomentWord] {
        let file = tools.appendingPathComponent("play-moments/test/sentences.json")
        let all = (try? Data(contentsOf: file)).map { MomentValue(any: try? JSONSerialization.jsonObject(with: $0)) } ?? .none
        var words: [MomentWord] = []
        for (index, part) in (all["rows"][name]["says"].words ?? "").components(separatedBy: "[").enumerated() {
            let halves = part.components(separatedBy: "]")
            if index > 0 { words.append(MomentWord(halves[0], at: "at.\(index)", kind: "material")) }
            words.append(MomentWord(index > 0 ? halves.dropFirst().joined() : part))
        }
        return words
    }

    /// A sentence with words that bring their own choices, each piece as the core sends it.
    static let choosing: [MomentWord] = {
        func piece(_ words: String, _ at: String, _ kind: String, _ value: MomentValue, _ all: [(MomentValue, String, [Double]?)]) -> MomentWord {
            MomentWord(.fields([
                "words": .words(words), "at": .words(at), "kind": .words(kind), "value": value, "choices": .list(all.map(\.0)), "names": .list(all.map { .words($0.1) }),
                "boxes": .list(all.map { $0.2.map { .list($0.map { .number($0) }) } ?? .none }),
            ]))
        }
        let third = 0.333
        let spots: [(String, String, [Double]?)] = [
            ("middle", "In the middle", [third, third, third, third]), ("top", "At the top", [third, 0, third, third]), ("bottom", "At the bottom", [third, 0.667, third, third]),
            ("left", "On the left", [0, third, third, third]), ("right", "On the right", [0.667, third, third, third]), ("top-left", "At the top left", [0, 0, third, third]),
            ("top-right", "At the top right", [0.667, 0, third, third]), ("pointer", "Where the pointer is", nil), ("anywhere", "Somewhere new every time", nil),
        ]
        return [
            MomentWord("When "),
            piece("it is the first time", "when.0.if.first", "choice", .yes(true), [(.yes(true), "For the first time", nil), (.yes(false), "Again", nil)]),
            MomentWord(", show a taco "),
            piece("in the middle", "do.1.with.place", "place", .words("middle"), spots.map { (.words($0.0), $0.1, $0.2) }),
            MomentWord(" "),
            piece("for everybody in the room", "who", "who", .words("room"), [
                (.words("me"), "Just me", nil), (.words("picked"), "A friend I pick", nil), (.words("room"), "Everybody in the room", nil),
                (.words("stream"), "Everybody watching", nil), (.words("together"), "Friends, together", nil),
            ]),
            MomentWord(", in "),
            piece("felt", "blanks.costume.start", "choice", .words("felt"), ["Felt", "Neon", "Clay", "Paper", "Jelly"].map { (.words($0.lowercased()), $0, nil) }),
            MomentWord(". "),
            piece("Never during a call or a show", "how.quiet", "choice", .words("skip"), [
                (.words("skip"), "Never during a call or a show", nil), (.words("words"), "Only as words during a call or a show", nil),
                (.words("play"), "Even during a call or a show", nil), (.words("later"), "After a call or a show", nil),
            ]),
            MomentWord("."),
        ]
    }()

    // MARK: Pictures

    private static let read = NSCache<NSString, NSImage>()

    static func picture(_ name: String) -> Image? {
        let folder = tools.appendingPathComponent("play-moments/pieces/pictures")
        let code = name.unicodeScalars.filter { $0.value != 0xFE0F }.map { String(format: "%04x", $0.value) }.joined(separator: "-")
        for file in ["\(name).svg", "emoji/3d/\(code).webp"] {
            if let image = load(file, folder.appendingPathComponent(file)) { return image }
        }
        return nil
    }

    private static func load(_ name: String, _ file: URL) -> Image? {
        if let kept = read.object(forKey: name as NSString) { return Image(nsImage: kept) }
        guard let image = NSImage(contentsOf: file) else { return nil }
        read.setObject(image, forKey: name as NSString)
        return Image(nsImage: image)
    }
}

private extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}

/// What a host would draw: stills here, as nothing moves in a picture.
private struct MadeUpPicture: View {
    let what: MomentPicture

    var body: some View {
        GeometryReader { space in
            ZStack {
                if what.kind == "moment" || what.value["do"] != .none {
                    MomentStill(row: what.size == .desktop ? plain : what.value, still: MadeUp.still("moment", what.value["id"].words ?? ""), shows: what.size == .small ? .small : .everything, picture: MadeUp.picture)
                } else if let words = what.value.words, words.hasPrefix("picture:") {
                    let name = String(words.dropFirst(8))
                    if let image = MadeUp.picture(name) {
                        image.resizable().scaledToFit().padding(space.size.height * 0.12)
                    } else {
                        Text(name).font(.system(size: space.size.height * 0.6))
                    }
                } else if let image = MadeUp.still(what.kind == "move" ? "motion" : what.kind, what.value.words ?? "") {
                    image.resizable().scaledToFit()
                } else if let image = MadeUp.picture("gold-coin") {
                    let tint = Color(hue: Double((what.value.words ?? "").utf8.reduce(7) { ($0 &* 31 &+ Int($1)) % 360 }) / 360, saturation: 0.5, brightness: 0.9)
                    image.resizable().scaledToFit().colorMultiply(tint).padding(space.size.height * 0.12)
                }
            }
            .frame(width: space.size.width, height: space.size.height)
        }
    }

    /// On a desktop only the things are drawn, not the moment's own ground.
    private var plain: MomentValue {
        guard case .fields(var fields) = what.value else { return what.value }
        fields["colour"] = nil
        return .fields(fields)
    }
}
