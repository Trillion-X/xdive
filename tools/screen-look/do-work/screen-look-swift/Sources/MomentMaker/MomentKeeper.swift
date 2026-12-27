import AppKit
import ScreenLookMacChrome
import SwiftUI

/// The maker's host for an app whose moments live in the keeper of `tools/play-moments`. It asks the keeper's verbs
/// (`HOW-THE-PARTS-TALK.md`) and remembers which rows are kept. The app says how its service is asked, and brings what only
/// an app has: pictures and sound.
@MainActor
public final class MomentKeeper {
    /// Asks the service `{op, …}`, for at most so many seconds. A no is an answer too: `{ok: false, words}`.
    public typealias Ask = (_ question: [String: Any], _ seconds: Double) async throws -> [String: Any]

    /// The service said no, in words for the person.
    public struct Refused: LocalizedError {
        public var errorDescription: String?
    }

    private let ask: Ask
    private let note: (String) -> Void
    private let still: (_ kind: String, _ word: String) -> Image?
    private let alive: (_ row: [String: Any], _ lives: @escaping (Bool) -> Void) -> AnyView?
    private let softly: (_ sound: String?) -> Void

    /// The rows as they are kept, by id.
    private var kept: [String: MomentValue] = [:]
    /// Made or changed by the person. The stills that came with the player don't show these.
    private var theirs: Set<String> = []
    /// What an AI wrote and nobody kept yet, and the name the service knows it by.
    private var makings: [String: String] = [:]
    /// The maker asks for the sentence, the head and the standing of a row one after the other. It is one answer.
    private var said: (row: MomentValue, answer: MomentValue)?
    private var isSoft = false

    /// - Parameters:
    ///   - note: Shows one line: why something didn't happen.
    ///   - still: The picture that was drawn of a choice or a moment (`MomentTables.still`).
    ///   - alive: A row that plays in a box (`MomentPictureView`), and says when it can be seen.
    ///   - softly: Plays `sound:swish` at a third, and with nil lets it go.
    public init(
        ask: @escaping Ask, note: @escaping (String) -> Void,
        still: @escaping (_ kind: String, _ word: String) -> Image?,
        alive: @escaping (_ row: [String: Any], _ lives: @escaping (Bool) -> Void) -> AnyView?,
        softly: @escaping (_ sound: String?) -> Void
    ) {
        self.ask = ask
        self.note = note
        self.still = still
        self.alive = alive
        self.softly = softly
    }

    /// For the maker and the wheel. An app that has friends, a voice or a camera sets `friends`, `send`, `listen` and `film` in it.
    public var host: MomentMakerHost {
        MomentMakerHost(
            find: { [self] search in
                switch search {
                case .moments(let words): return (try? await groups(["words": .words(words)])) ?? []
                // Where the word stands decides too: what ends a moment is more than what starts one.
                case .choices(let kind, let words, _, let at): return (try? await groups(["choices": .words(kind), "words": .words(words), "at": .words(at)])) ?? []
                }
            },
            read: { [self] in await reading($0)["sentence"]["parts"].list.map(MomentWord.init) },
            put: { [self] row, at, value in
                try await asks("moments_change", ["row": row, "keep": .yes(false), "put": .fields(["at": .words(at), "value": value])])["row"]
            },
            make: { [self] in try await make($0, $1) },
            play: { [self] in play($0, $1) },
            stop: { [self] in stop($0) },
            keep: { [self] in try await keep($0) },
            view: { [self] in picture($0) },
            head: { [self] in await reading($0)["sentence"]["head"].list.map(MomentWord.init) },
            stands: { [self] in await stands($0) },
            forget: { [self] in try await forget($0, isBack: $1) },
            note: { [self] in note($0) }
        )
    }

    /// `moments_find` with whatever it takes, such as `["loved": .yes(true)]`.
    public func groups(_ asked: [String: MomentValue]) async throws -> [MomentGroup] {
        let isMoment = asked["choices"] == nil
        return try await asks("moments_find", asked)["groups"].list.map { group in
            let id = group["id"].words ?? ""
            return MomentGroup(
                id: id, name: group["name"].words ?? "", items: group["items"].list.map { item($0, isMoment: isMoment) },
                isReadyMade: group["home"] != .yes(true) && id != "yours" && !id.hasPrefix("own:")
            )
        }
    }

    /// One moment by its id, to open it in the maker.
    public func moment(_ id: String) async throws -> MomentItem { hold(try await asks("moments_read", ["id": .words(id)])) }

    /// A row as it was last seen, without asking.
    public func known(_ id: String) -> MomentValue? { kept[id] }

    /// Asks one verb. Throws when the service says no, or can't be reached.
    @discardableResult
    public func asks(_ op: String, _ more: [String: MomentValue], seconds: Double = 4) async throws -> MomentValue {
        let answer = MomentValue(any: try await ask(more.mapValues(\.any).merging(["op": op]) { $1 }, seconds))
        guard answer["ok"] != .yes(false) else { throw Refused(errorDescription: answer["words"].words) }
        return answer
    }

    /// One picture as the maker shows it: a choice, or a moment, alive or still.
    public func picture(_ asked: MomentPicture) -> AnyView {
        guard case .fields = asked.value else { return AnyView(choice(asked.kind, asked.value.words ?? "")) }
        let id = asked.value["id"].words ?? ""
        let isAsItCame = kept[id] == asked.value && !theirs.contains(id)
        let image = isAsItCame && asked.size != .small ? still("moment", asked.value["still"].words ?? id) : nil
        return AnyView(LivingMoment(isAlive: asked.alive) { [self] shows in
            MomentStill(row: asked.value, still: image, shows: shows ?? (asked.size == .small ? .small : .everything)) { [self] in still("picture", $0) }
        } alive: { [self] lives in
            (asked.value.any as? [String: Any]).flatMap { alive($0, lives) }
        })
    }

    @ViewBuilder
    private func choice(_ kind: String, _ word: String) -> some View {
        if let image = still(kind, word) {
            image.resizable().scaledToFit()
        } else if word.hasPrefix("picture:") {
            // An emoji nobody has drawn.
            Text(word.dropFirst(8)).font(.system(size: 28)).minimumScaleFactor(0.3)
        }
    }

    // MARK: Rows

    /// A row the service gave back, as it is kept there now.
    private func hold(_ answer: MomentValue) -> MomentItem {
        remember(answer["row"], isTheirs: answer["yours"] == .yes(true))
        var item = MomentItem(moment: answer["row"], words: answer["words"].words, loved: answer["loved"] == .yes(true))
        (item.comes, item.on) = (answer["comes"].words, answer["on"] == .yes(true))
        return item
    }

    private func remember(_ row: MomentValue, isTheirs: Bool) {
        guard let id = row["id"].words else { return }
        kept[id] = row
        if isTheirs { theirs.insert(id) } else { theirs.remove(id) }
    }

    private func item(_ item: MomentValue, isMoment: Bool) -> MomentItem {
        if isMoment { remember(item["value"], isTheirs: item["yours"] == .yes(true)) }
        let id = item["id"].words ?? ""
        let box = item["box"].list.compactMap(\.number)
        return MomentItem(
            id: id, name: item["name"].words ?? id, words: item["words"].words ?? "", value: item["value"], loved: item["loved"] == .yes(true),
            symbol: item["symbol"].words ?? MomentCardModel.symbol(in: item["icon"].words), box: box.isEmpty ? nil : box, asks: item["asks"].words,
            comes: item["comes"].words, on: item["on"] == .yes(true)
        )
    }

    /// One that is kept as it is has a name. Anything else is sent whole.
    private func named(_ row: MomentValue) -> [String: MomentValue] {
        if let id = row["id"].words, kept[id] == row { return ["id": .words(id)] }
        return ["row": row]
    }

    private func reading(_ row: MomentValue) async -> MomentValue {
        if let said, said.row == row { return said.answer }
        guard let answer = try? await asks("moments_read", ["row": row]) else { return .none }
        said = (row, answer)
        return answer
    }

    private func stands(_ row: MomentValue) async -> MomentStanding? {
        let answer = await reading(row)
        // It may be switched on or off while the row stays the same, so the next one asks again.
        said = nil
        guard case .fields = answer else { return nil }
        let leaves: [String: MomentStanding.Leaves] = ["gone": .nothing, "as-it-came": .theOriginal]
        return MomentStanding(
            comes: answer["comes"].words, on: answer["on"] == .yes(true), isKept: row["id"].words.flatMap { kept[$0] } == row,
            asks: answer["asks"].words, leaves: answer["forget"].words.flatMap { leaves[$0] }
        )
    }

    private func forget(_ row: MomentValue, isBack: Bool) async throws -> Bool {
        let id = row["id"]
        let answer = try await asks("moments_forget", isBack ? ["id": id, "undo": .yes(true)] : ["id": id])
        if isBack {
            _ = hold(answer)
        } else if let id = id.words {
            kept[id] = nil
            theirs.remove(id)
        }
        return answer["undo"] != .yes(false)
    }

    /// An AI writes it, which takes 10 to 60 seconds.
    private func make(_ words: String, _ before: MomentValue?) async throws -> MomentValue {
        var question: [String: MomentValue] = ["words": .words(words)]
        if let before { question.merge(named(before).merging(["keep": .yes(false)]) { $1 }) { $1 } }
        let answer = try await asks(before == nil ? "moments_make" : "moments_change", question, seconds: 90)
        if let id = answer["row"]["id"].words, let making = answer["making"].words { makings[id] = making }
        return answer["row"]
    }

    private func keep(_ what: MomentKeep) async throws -> MomentItem {
        switch what {
        case .moment(let row):
            let id = row["id"].words ?? ""
            if kept[id] != nil { return hold(try await asks("moments_change", ["id": .words(id), "row": row])) }
            return hold(try await asks("moments_make", makings[id].map { ["row": row, "making": .words($0)] } ?? ["row": row]))
        case .love(var row, let isLoved):
            if kept[row["id"].words ?? ""] == nil { row = try await keep(.moment(row)).value }
            return hold(try await asks("moments_change", ["id": row["id"], "loved": .yes(isLoved)]))
        case .on(var row, let isOn):
            if isOn, let asks = await stands(row)?.asks {
                var item = MomentItem(moment: row)
                item.asks = asks
                return item
            }
            if isOn, kept[row["id"].words ?? ""] != row { row = try await keep(.moment(row)).value }
            return hold(try await asks("moments_change", ["id": row["id"], "on": .yes(isOn)]))
        case .file(let file):
            let ready = OwnPicture.ready(file)
            defer { if ready != file { try? FileManager.default.removeItem(at: ready.deletingLastPathComponent()) } }
            return item(try await asks("moments_piece", ["file": .words(ready.path)], seconds: 20), isMoment: false)
        case .picture(let picture):
            let file = try OwnPicture.write(picture, named: "My picture")
            defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
            return try await keep(.file(file))
        }
    }

    // MARK: Playing

    private func play(_ row: MomentValue, _ how: MomentPlay) {
        if how == .softly {
            isSoft = true
            return softly(row.words)
        }
        var question = named(row)
        question["pressed"] = .yes(how != .automatic)
        if case .at(let point) = how, let screen = NSScreen.screens.first(where: { $0.frame.contains(point) })?.frame {
            question["event"] = .fields(["it": .list([.number((point.x - screen.minX) / screen.width), .number((screen.maxY - point.y) / screen.height)])])
        }
        say { [self] in try await asks("moments_play", question)["words"].words }
    }

    /// The maker names what it wants stopped: a preview, or a moment that runs. Nil is everything.
    private func stop(_ id: String?) {
        if isSoft {
            isSoft = false
            softly(nil)
            if id != nil { return }
        }
        say { [self] in
            // Stopped by itself a moment earlier: nobody has to hear that.
            _ = try? await asks("moments_stop", id.map { ["id": .words($0)] } ?? [:])
            return nil
        }
    }

    private func say(_ does: @escaping () async throws -> String?) {
        Task {
            do { if let words = try await does() { note(words) } } catch { note(error.localizedDescription) }
        }
    }
}

/// A picture of the person's own on its way to the player: a photo from a phone is turned upright, made small enough for a
/// screen, and written in a way that every page can draw.
enum OwnPicture {
    /// A thing on the screen is never drawn bigger.
    static let most = 1024
    private static let plays: Set<String> = ["public.png", "public.jpeg", "com.compuserve.gif", "org.webmproject.webp"]

    /// The file itself, when it is no picture or can be drawn as it is. Otherwise a new one, alone in a folder of its own.
    static func ready(_ file: URL) -> URL {
        guard let source = CGImageSourceCreateWithURL(file as CFURL, nil), let type = CGImageSourceGetType(source) as String?,
              let facts = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let wide = facts[kCGImagePropertyPixelWidth] as? Int, let tall = facts[kCGImagePropertyPixelHeight] as? Int else { return file }
        // One that moves would stand still.
        let moves = CGImageSourceGetCount(source) > 1
        let isUpright = (facts[kCGImagePropertyOrientation] as? Int ?? 1) == 1
        if plays.contains(type), moves || (isUpright && max(wide, tall) <= most) { return file }
        let how = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: most] as CFDictionary
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, how),
              let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else { return file }
        return (try? write(png, named: file.deletingPathExtension().lastPathComponent)) ?? file
    }

    static func write(_ picture: Data, named name: String) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("own-picture-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("\(name).png")
        try picture.write(to: file)
        return file
    }
}

/// The still, until the living one can be seen in front of it. Both at once would show every thing twice.
private struct LivingMoment<Still: View>: View {
    let isAlive: Bool
    let still: (_ shows: MomentStill.Shows?) -> Still
    let alive: (_ lives: @escaping (Bool) -> Void) -> AnyView?

    @State private var lives = false

    var body: some View {
        ZStack {
            still(isAlive && lives ? .ground : nil)
            if isAlive { alive { lives = $0 } }
        }
        .onChange(of: isAlive) { _, now in if !now { lives = false } }
    }
}
