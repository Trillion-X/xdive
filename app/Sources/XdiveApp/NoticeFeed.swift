// The notification bell's list in the voice app: the shared list, filled by what the app already hears. What an AI does is
// what the service tells about every AI on this Mac (`ais:doing`). An AI it does not tell about is known by the work it
// says it does (`working_on`). The list is the only memory: what is still open is read from its rows, so a row from before
// a restart closes like any other as soon as the service has answered.
// It makes no sound, asks nothing over the network and starts no timer. It touches the disk only through the load and save
// functions it is given.

import Foundation
import ScreenLookMacChrome
import XdiveClient
import XdiveCore

@MainActor
final class NoticeFeed {
    static let limit = 200
    static let joinedKept = 100

    /// The app's one list. It lives in memory until the app, at its start, opens the saved one: a test or a picture never
    /// touches the person's list.
    private(set) static var shared = NoticeFeed()

    /// notices.json, beside chimes-schedules.json.
    static func openSaved() {
        let store = NoticeStore(url: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".xdive/notices.json"))
        shared = NoticeFeed(load: { store.load() }, save: { store.save($0) })
    }

    let center: NoticeCenter
    private let kinds: NoticeKinds
    private let now: () -> Double
    private var serial = 0
    /// The newest lists: the AIs at work (nil until the service told), the AIs the app shows, and whom the person muted
    /// (an id or a lowercased name).
    private var atWork: [AIAtWork]?
    private var actors: [ActorSeen] = []
    private var roster: [ActorSeen] = []
    private var decisions: [CoordinatorDecisionItem] = []
    private var questions: [String: String] = [:]
    private var muted: Set<String> = []

    /// Who works now is told again after a restart, so it is not saved.
    init(kinds: NoticeKinds = .bundled(), now: @escaping () -> Double = { Date().timeIntervalSince1970 * 1000 },
         load: () -> Data? = { nil }, save: @escaping (Data) -> Void = { _ in }) {
        self.now = now
        self.kinds = kinds
        center = NoticeCenter(kinds: kinds, limit: Self.limit, now: now, lasts: { !$0.running && !$0.id.hasPrefix("private-reply:") }, load: load, save: save)
    }

    // MARK: - What the app hears

    /// What every AI on this Mac does now, always the whole list.
    func aisAtWork(_ rows: [AIAtWork]) {
        atWork = rows
        refresh()
    }

    /// The AIs the app shows now, and whom the person muted.
    func actorsSeen(_ list: [ActorSeen], muted: Set<String>, roster: [ActorSeen]? = nil) {
        self.roster = roster ?? list
        actors = list
        self.muted = muted
        if decisions.isEmpty { refresh() } else { decisionsPending(decisions) }
    }

    /// An AI came. That calls nobody. Everybody who came is in one row, which opens to each of them. What an AI does is in a
    /// row of its own.
    func joined(_ actor: ActorSeen) {
        let id = Self.rowID(of: actor)
        var row = ai("joined:" + id, "joined", title: title(actor), face: face(actor), news: false, quiet: true)
        (row.group, row.about) = ("joined", id)
        put([row])
        center.forget(ids: Set(records("joined:").dropFirst(Self.joinedKept).map(\.id)))
    }

    /// Something said in the room or in an AI's text: the AI's row when the speaker is an AI the app lists, else a person.
    func heard(_ actor: ActorSeen?, id: String, name: String, provider: String?, text: String) {
        if let actor { aiSaid(actor, text: text) } else { personSaid(id: id, name: name, provider: provider, text: text) }
    }

    /// An AI's words are its one row's newest words. While it works they call nobody.
    func aiSaid(_ actor: ActorSeen, text: String) {
        let words = clean(text)
        guard !words.isEmpty else { return }
        let id = Self.rowID(of: actor)
        let old = held(id)
        if var works = old, works.running {
            works.detail = words
            put([works])
        } else {
            put([ai(id, "said", title: old?.title ?? title(actor), face: old?.face ?? face(actor), detail: words, news: true, quiet: isMuted(actor))])
        }
    }

    /// A person in the room said something: a row for each person (repeats group), with Reply.
    func personSaid(id speakerID: String, name: String, provider: String?, text: String) {
        let words = clean(text)
        guard !words.isEmpty else { return }
        serial += 1
        put([NoticeRecord(id: "said:\(Int(now()))-\(serial)", group: "person:\(speakerID)", kind: "person-message", title: name, detail: words,
                          face: NoticeFace(name: name, id: speakerID.isEmpty ? nil : speakerID, provider: provider),
                          actions: [NoticeAction(id: "reply", label: "Reply", icon: "Reply")], at: now(), about: speakerID)])
    }

    /// What a moment only said, because the person was busy: one row for all of it, and it calls nobody.
    func momentSaid(_ title: String, _ words: String, about id: String?) {
        serial += 1
        put([NoticeRecord(id: "moment:\(Int(now()))-\(serial)", group: "moments", kind: "moment", title: title, detail: words,
                          actions: id == nil ? [] : [Self.press], at: now(), read: true, quiet: true, about: id)])
    }

    /// Why the recorder could not save a clip.
    func clipFailed(_ words: String) {
        serial += 1
        put([NoticeRecord(id: "moment:clip-\(serial)", group: "moments", kind: "moment", title: "No clip", detail: words,
                          actions: [], at: now())])
    }

    /// The answers the app is waiting for, as the service lists them. One that has gone was answered, or its time ran out.
    func decisionsPending(_ items: [CoordinatorDecisionItem]) {
        decisions = items
        let before = Set(questions.keys)
        questions = [:]
        let notices = items.map { item in
            let asker = item.asker(in: roster)
            if let asker, questions[Self.rowID(of: asker)] == nil { questions[Self.rowID(of: asker)] = item.displayQuestion }
            return question(item, asker: asker)
        }
        bring(notices, closing: "needs:")
        refresh(previouslyAsked: before)
    }

    func privateReplies(_ replies: [[String: String]]) {
        let pending = replies.compactMap { reply -> NoticeRecord? in
            guard let id = reply["id"], let name = reply["name"], let why = reply["why"] else { return nil }
            let rowID = "private-reply:" + id
            let words = held(rowID)?.expandedText
            var actions = [NoticeAction(id: "play", label: "Hear on this Mac"),
                           NoticeAction(id: "discard", label: "Discard")]
            if words == nil { actions.insert(NoticeAction(id: "read", label: "Read it"), at: 0) }
            var row = NoticeRecord(id: rowID, kind: "needs-you", title: "\(name) has a private reply",
                                   detail: why, running: true, actions: actions, at: now(), about: id)
            row.expandedText = words
            return row
        }
        center.forget(ids: Set(records("private-reply:").map(\.id)).subtracting(pending.map(\.id)))
        bring(pending)
    }

    func showPrivateReply(_ id: String, text: String) {
        guard var row = held("private-reply:" + id) else { return }
        row.expandedText = text
        row.actions.removeAll { $0.id == "read" }
        put([row])
    }

    func hidePrivateReplies() {
        let opened = records("private-reply:").filter { $0.expandedText != nil }
        guard !opened.isEmpty else { return }
        let closed = opened.map { row -> NoticeRecord in
            var row = row
            row.expandedText = nil
            if !row.actions.contains(where: { $0.id == "read" }) {
                row.actions.insert(NoticeAction(id: "read", label: "Read it"), at: 0)
            }
            return row
        }
        // NoticeCenter merges updates and keeps omitted nil fields, so drop the open rows first.
        center.forget(ids: Set(closed.map(\.id)))
        put(closed)
    }

    func voiceProblem(_ words: String) {
        put([NoticeRecord(id: "voice:problem", kind: "ai-failed", title: "xdive", detail: words, at: now(), read: false)])
    }

    /// Once a later one is saved, there is nothing to do about the one that wasn't. Any other trouble with a voice stays.
    func voiceWasSaved(_ isSaved: Bool) {
        let notSaved = "That voice wasn't saved. Try it again or pick another one."
        if !isSaved { voiceProblem(notSaved) } else if held("voice:problem")?.detail == notSaved { center.forget(ids: ["voice:problem"]) }
    }

    /// The person's answer was not taken: somebody was faster, its time ran out, or it did not reach the service.
    func answerNotTaken(_ id: String, stillAsked: Bool) {
        guard var row = held("needs:\(id)") else { return }
        if stillAsked {
            row.chips = [NoticeChip(text: "That did not go through. Try again.", tone: "red")]
            put([row])
        } else {
            put([closed(row, "Already answered, or out of time")])
            decisionsPending(decisions.filter { $0.id != id })
        }
    }

    /// The files in the inbox. One that has left it was cleared or sent on.
    func dropsInbox(_ items: [LocketDropItem]) {
        bring(items.map { item in
            let sender = actors.first { $0.id == item.fromActorID }
            let name = sender?.name ?? item.senderDisplayName
            return NoticeRecord(id: "drop:\(item.id)", kind: "transfer", title: name, detail: item.summaryText,
                                face: NoticeFace(name: name, id: item.fromActorID, provider: sender?.provider), actions: [Self.press], at: now(), read: item.acked,
                                about: item.id)
        }, closing: "drop:")
    }

    // MARK: - An AI's one row

    /// One AI, one row: its chat's session, which stays the same when it connects anew. An AI with none goes by the app's key.
    static func rowID(of actor: ActorSeen) -> String {
        "ai:" + ([actor.sessionId, actor.canonicalKey].compactMap { $0 }.first { !$0.isEmpty } ?? actor.id)
    }

    static func rowID(of ai: AIAtWork) -> String { "ai:" + (ai.session ?? ai.id) }

    /// Brings every AI's row to what both lists say now. Working and idle are no news. A finish and a question are.
    private func refresh(previouslyAsked: Set<String> = []) {
        var next: [NoticeRecord] = []
        for work in atWork ?? [] where work.parent == nil { // one that another AI started for itself has no row
            let actor = actors.first(where: work.isWork)
            let title = actor.map { self.title($0, chat: work.title) } ?? clean(work.title ?? "")
            guard !title.isEmpty else { continue } // one the app doesn't show, in a chat nobody named
            let ask = actor.flatMap { questions[Self.rowID(of: $0)] }
            let state = ask == nil ? work.state : "needs-you"
            let words = ask ?? (work.needsYou ? "Waiting for you" : actor?.speaking == true ? "Speaking" : work.outcome ?? work.say)
            next.append(ai(Self.rowID(of: work), state, title: title, say: words,
                           face: actor.map(face) ?? NoticeFace(name: title, id: "session:\(work.id)", provider: work.provider),
                           news: !work.isWorking && ask == nil, quiet: actor.map(isMuted) ?? muted.contains(title.lowercased())))
        }
        for actor in actors where !next.contains(where: { $0.id == Self.rowID(of: actor) }) {
            let work = clean(actor.working_on ?? "")
            if let ask = questions[Self.rowID(of: actor)] {
                next.append(ai(Self.rowID(of: actor), "needs-you", title: title(actor), say: ask, face: face(actor), news: false, quiet: isMuted(actor)))
            } else if !work.isEmpty || actor.speaking {
                next.append(ai(Self.rowID(of: actor), "working", title: title(actor), say: actor.speaking ? "Speaking" : nil,
                               face: face(actor), detail: actor.speaking ? nil : work, news: false, quiet: isMuted(actor)))
            }
        }
        let told = Set(next.map(\.id)), here = Set(actors.map(Self.rowID))
        for old in records("ai:") where !told.contains(old.id) {
            let asked = old.kind == "ai-needs-you"
            guard !asked || atWork != nil || previouslyAsked.contains(old.id) else { continue } // the service has not told yet who still asks
            // Nobody says any more that it works or asks: it has finished, or it left. A finish the person has read is an AI
            // that is idle now.
            let ended = old.running || asked, finished = ended && here.contains(old.id)
            guard ended || (old.read && here.contains(old.id)) else { continue }
            next.append(ai(old.id, finished ? "finished" : "idle", title: old.title, face: old.face, news: finished, quiet: old.quiet))
        }
        bring(next)
    }

    /// `state` is the word the service and the kinds file share: working, needs-you, finished, failed, idle or said.
    private func ai(_ id: String, _ state: String, title: String, say: String? = nil, face: NoticeFace?, detail: String? = nil, news: Bool,
                    quiet: Bool) -> NoticeRecord {
        let kind = "ai-\(state)"
        var face = face
        face?.tone = state == "needs-you" ? "hold" : nil
        // NoticeCenter merges updates. Omitting the field would keep the previous task under the question.
        return NoticeRecord(id: id, kind: kind, title: title, detail: state == "needs-you" ? "" : detail, face: face,
                            chips: [NoticeChip(text: say ?? (state == "finished" ? "Done" : kinds.stateWords[state] ?? state), tone: kinds.look(for: kind).rawTone)],
                            running: state == "working", actions: [Self.press], at: now(), read: !news, quiet: quiet)
    }

    private func question(_ item: CoordinatorDecisionItem, asker: ActorSeen?) -> NoticeRecord {
        let name = asker.map { title($0) } ?? item.actorName ?? item.workerID
        let id = "needs:\(item.id)"
        return NoticeRecord(id: id, kind: name == nil ? "needs-you" : "ai-needs-you", title: item.displayQuestion, detail: item.summary,
                            face: name.map { NoticeFace(name: $0, id: asker?.id ?? item.workerID, provider: asker?.provider, tone: "hold") },
                            chips: held(id)?.chips ?? [], actions: item.choices.map { NoticeAction(id: $0.id, label: $0.label) }, at: now(), about: item.id)
    }

    // MARK: - The list as memory

    private static let press = NoticeAction(id: "open", label: "Open", press: true)

    private func records(_ prefix: String) -> [NoticeRecord] {
        center.rows.flatMap(\.members).filter { $0.id.hasPrefix(prefix) }
    }

    private func held(_ id: String) -> NoticeRecord? { records(id).first { $0.id == id } }

    /// What can still be pressed. A closed row has no buttons.
    private func unanswered(_ prefix: String) -> [NoticeRecord] { records(prefix).filter { !$0.actions.isEmpty } }

    private func closed(_ row: NoticeRecord, _ words: String) -> NoticeRecord {
        var row = row
        row.face?.tone = nil
        row.detail = words
        row.actions = []
        row.chips = []
        row.read = true
        return row
    }

    /// Writes only the rows that change. A row that keeps its kind keeps its time, its read mark and its last words too.
    /// `closing`: rows of that name which are open and not among these are closed.
    private func bring(_ rows: [NoticeRecord], closing prefix: String? = nil) {
        let changed = rows.compactMap { row -> NoticeRecord? in
            guard let old = held(row.id) else { return row }
            var row = row
            row.detail = row.detail ?? old.detail
            if row.kind == old.kind || row.id.hasPrefix("needs:") { (row.at, row.read) = (old.at, old.read) }
            // A missing key keeps its old value in NoticeCenter. Drop the stale attribution when a namesake joins.
            if row.face == nil && old.face != nil && row.id.hasPrefix("needs:") { center.forget(ids: [row.id]) }
            return row == old ? nil : row
        }
        let gone = prefix.map(unanswered)?.filter { old in !rows.contains { $0.id == old.id } } ?? []
        put(changed + gone.map { closed($0, "Done") })
    }

    private func put(_ rows: [NoticeRecord]) {
        guard !rows.isEmpty, let data = try? JSONEncoder().encode(rows) else { return }
        center.take(data)
    }

    // MARK: - Words

    /// Its name, then its chat. `chat`: what the service calls the chat, when the app's list has no name for it yet.
    private func title(_ actor: ActorSeen, chat: String? = nil) -> String {
        let name = ActiveActors.shortName(for: actor.name), chat = ActiveActors.cleanedSessionTitle(for: actor) ?? clean(chat ?? "")
        return chat.isEmpty || chat == name ? name : "\(name) · \(chat)"
    }

    /// Their face, by the key that outlives a connection, and the icon of the app they run in.
    private func face(_ actor: ActorSeen) -> NoticeFace {
        let app = actor.harnessId.flatMap { $0.isEmpty ? nil : $0 }
        return NoticeFace(name: actor.name, id: actor.canonicalKey ?? actor.id, provider: app ?? actor.provider)
    }

    private func isMuted(_ actor: ActorSeen) -> Bool { muted.contains(actor.id) || muted.contains(actor.name.lowercased()) }

    private func clean(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
}

/// The saved list: read once at start, written whole when it changes, readable only by the person. A file that cannot
/// be read is left alone (the list starts empty) and is moved aside before anything is written over it.
final class NoticeStore {
    private let url: URL
    private var unreadable = false

    init(url: URL) {
        self.url = url
    }

    func load() -> Data? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        guard let data = try? Data(contentsOf: url), (try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])) != nil else {
            unreadable = true
            return nil
        }
        return data
    }

    func save(_ data: Data) {
        let folder = url.deletingLastPathComponent()
        if unreadable {
            let aside = folder.appendingPathComponent("notices-unreadable-\(Int(Date().timeIntervalSince1970)).json")
            guard (try? FileManager.default.moveItem(at: url, to: aside)) != nil else { return }
            unreadable = false
        }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        guard (try? data.write(to: url, options: .atomic)) != nil else { return }
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}
