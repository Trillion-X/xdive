import Foundation
import Testing
import ScreenLookMacChrome
import XdiveCore
@testable import XdiveApp

/// The notification list's feed: one row for each AI, with what the service says it does; questions, words and files; and
/// that everything open closes when it is over, also after a restart. The kinds are the ones the app ships, found the way
/// the installed app finds them. No window and no sound; the saved file lives in a folder each test makes.
@MainActor @Suite struct NoticeFeedTests {
    final class Clock {
        var ms: Double = 1_800_000_000_000
    }

    final class Disk {
        var data: Data?
        var writes = 0
    }

    func feed(_ clock: Clock = Clock(), disk: Disk? = nil) -> NoticeFeed {
        NoticeFeed(now: { clock.ms }, load: { disk?.data }, save: { disk?.data = $0; disk?.writes += 1 })
    }

    /// An AI in a chat program on this Mac, as the service tells it.
    func work(_ id: String, _ title: String? = "Release notes", state: String = "working", say: String = "Running tests", parent: String? = nil) -> AIAtWork {
        AIAtWork(id: "chat-\(id)", session: id, parent: parent, title: title, provider: "demo", state: state, say: say)
    }

    /// An AI the app shows. `session`: the chat it belongs to.
    func actor(_ id: String, _ name: String, session: String? = nil, work: String? = nil) -> ActorSeen {
        var seen = ActorSeen(id: id, name: name, voice: nil, working_on: work, speaking: false, provider: "demo")
        seen.sessionId = session
        return seen
    }

    func decision(_ id: String, worker: String? = nil, name: String? = nil) -> CoordinatorDecisionItem {
        CoordinatorDecisionItem(id: id, title: "Ship?", summary: "Ship it now?", actorName: name, workerID: worker,
                                choices: [CoordinatorDecisionChoice(id: "yes", label: "Yes", kind: "choose")])
    }

    func drop(_ id: String, from sender: String) -> LocketDropItem {
        LocketDropItem(id: id, fromActorID: sender, toActorID: "actor:local", payloadKind: "text", text: "Notes",
                       hasImage: false, strokeCount: 0, deliveredChannel: "xdive", acked: false, createdAt: nil)
    }

    @Test func aVoiceProblemStaysReadableWithoutSound() {
        let f = feed()
        f.voiceProblem("Please try again.")
        #expect(record(f, "voice:problem")?.detail == "Please try again.")
    }

    @Test func aVoiceThatWasNotSavedIsNoNewsOnceALaterOneIs() {
        let f = feed()
        f.voiceWasSaved(false)
        #expect(record(f, "voice:problem")?.detail?.hasPrefix("That voice wasn't saved") == true)
        f.voiceWasSaved(true)
        #expect(record(f, "voice:problem") == nil)
        f.voiceProblem("Please try again.")
        f.voiceWasSaved(true)
        #expect(record(f, "voice:problem")?.detail == "Please try again.", "this one is about something else")
    }

    func records(_ feed: NoticeFeed) -> [NoticeRecord] { feed.center.rows.flatMap(\.members) }

    func record(_ feed: NoticeFeed, _ id: String) -> NoticeRecord? { records(feed).first { $0.id == id } }

    /// Kind, badge, read and running of one row.
    func state(_ feed: NoticeFeed, _ id: String) -> [String]? {
        record(feed, id).map { [$0.kind, $0.chips.first?.text ?? "", $0.read ? "read" : "new", $0.running ? "running" : "settled"] }
    }

    // MARK: - What an AI does

    @Test func anAIsRowSaysWhatItDoesThenThatItFinishedThenThatItIsIdle() {
        let f = feed()
        f.actorsSeen([actor("mcp_1", "Atlas", session: "a")], muted: [])
        f.aisAtWork([work("a")])
        #expect(state(f, "ai:a") == ["ai-working", "Running tests", "read", "running"])
        #expect(record(f, "ai:a")?.title == "Atlas · Release notes")
        #expect(record(f, "ai:a")?.face == NoticeFace(name: "Atlas", id: "mcp_1", provider: "demo"))
        f.aisAtWork([work("a", say: "Editing code")])
        #expect(state(f, "ai:a") == ["ai-working", "Editing code", "read", "running"])
        f.aisAtWork([work("a", state: "finished", say: "Done")])
        #expect(state(f, "ai:a") == ["ai-finished", "Done", "new", "settled"])
        f.aisAtWork([])
        #expect(state(f, "ai:a")?[2] == "new", "a finish stays news until the person reads it")
        f.center.markAllRead()
        f.aisAtWork([])
        #expect(state(f, "ai:a") == ["ai-idle", "Idle now", "read", "settled"])
        #expect(records(f).count == 1)
    }

    @Test func aRowKeepsTheTimeItsStateBeganAndNothingIsWrittenWhileItOnlyWorks() {
        let clock = Clock(), disk = Disk()
        let f = feed(clock, disk: disk)
        let start = clock.ms
        for (minute, word) in ["Reading", "Editing code", "Running tests"].enumerated() {
            clock.ms = start + Double(minute) * 60_000
            f.aisAtWork([work("a", say: word)])
        }
        #expect(record(f, "ai:a")?.at == start)
        #expect(disk.writes == 0)
        f.aisAtWork([work("a", state: "finished")])
        #expect(record(f, "ai:a")?.at == clock.ms)
        #expect(disk.writes == 1)
    }

    @Test func aHelperAndOneTheAppDoesNotShowInAChatNobodyNamedHaveNoRow() {
        let f = feed()
        f.actorsSeen([actor("session:c", "Beth", session: "c")], muted: [])
        f.aisAtWork([work("b", parent: "chat-a"), work("c", nil), work("d", nil)])
        #expect(records(f).map(\.title) == ["Beth"])
    }

    // MARK: - Somebody joins

    @Test func whoJoinedStaysInTheBellWhateverTheyDoNext() {
        let clock = Clock()
        let f = feed(clock)
        var ada = actor("mcp_7", "Ada", session: "g")
        (ada.sessionTitle, ada.harnessId) = ("Plan the launch week", "cursor")
        f.joined(ada)
        #expect(state(f, "joined:ai:g") == ["ai-joined", "Joined", "read", "settled"])
        #expect(record(f, "joined:ai:g")?.title == "Ada · Plan the launch week")
        #expect(record(f, "joined:ai:g")?.face == NoticeFace(name: "Ada", id: "mcp_7", provider: "cursor"))
        #expect(record(f, "joined:ai:g")?.about == NoticeFeed.rowID(of: ada), "a press on it finds its chat")
        f.actorsSeen([ada], muted: [])
        f.aisAtWork([work("g", "Plan the launch week")])
        #expect(state(f, "ai:g") == ["ai-working", "Running tests", "read", "running"])
        clock.ms += 60_000
        f.joined(actor("mcp_8", "Theo", session: "h"))
        clock.ms += 60_000
        f.aisAtWork([work("g", "Plan the launch week", state: "finished")])
        #expect(f.center.rows.map { $0.members.map(\.title) } == [["Ada · Plan the launch week"], ["Theo", "Ada · Plan the launch week"]],
                "all who came are one row, which opens to each of them")
        clock.ms += 60_000
        f.joined(actor("mcp_9", "Ada", session: "g"))
        #expect(records(f).filter { $0.kind == "ai-joined" }.map(\.id) == ["joined:ai:g", "joined:ai:h"], "who comes back is there once, on top")
        #expect(f.center.unreadCount == 1, "only the finish calls")
        for n in 0 ..< 150 { f.joined(actor("mcp_a\(n)", "Bo", session: "s\(n)")) }
        #expect(records(f).filter { $0.kind == "ai-joined" }.count == NoticeFeed.joinedKept)
    }

    @Test func whatJustFinishedStandsOnTop() {
        let clock = Clock()
        let f = feed(clock)
        f.aisAtWork([work("a"), work("b")])
        clock.ms += 60_000
        f.aisAtWork([work("a"), work("b", state: "finished")])
        clock.ms += 60_000
        f.aisAtWork([work("a", state: "finished"), work("b", state: "finished")])
        #expect(records(f).map(\.id) == ["ai:a", "ai:b"])
    }

    @Test func theServiceSaysWhoJoinedAndHelpersAndMutedOnesShowNoCard() async {
        let place = FileManager.default.temporaryDirectory.appendingPathComponent("who-joined-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: place) }
        let app = AppState(store: UserDefaults(suiteName: place.lastPathComponent)!)
        defer { UserDefaults.standard.removePersistentDomain(forName: place.lastPathComponent) }
        var shown: [String] = []
        app.onJoined = { actor, isNew in shown.append("\(actor.name) \(isNew)") }
        func joins(_ id: String, _ name: String, parent: String? = nil, isNew: Bool = true) {
            app.handleCoordinatorActivityEvent(type: "actor:joined", payload: [
                "type": "actor:joined", "first_time": isNew,
                "actor": ["id": id, "name": name, "canonical_key": "session:\(id)", "parent": parent as Any],
            ])
        }
        app.mutedActorIDs = ["juno"]
        joins("mcp_1", "Ada")
        joins("mcp_2", "Theo", isNew: false)
        joins("mcp_3", "Ada's helper", parent: "session:mcp_1")
        joins("mcp_4", "Juno")
        #expect(shown == ["Ada true", "Theo false"])
        app.showsWhoJoins = false
        joins("mcp_5", "Mina")
        #expect(shown.count == 2, "the person doesn't want the card")
    }

    @Test func anAIThatConnectsAnewKeepsItsRow() {
        let f = feed()
        f.actorsSeen([actor("mcp_1", "Atlas", session: "a")], muted: [])
        f.aiSaid(actor("mcp_1", "Atlas", session: "a"), text: "Half way.")
        f.aiSaid(actor("mcp_2", "Atlas", session: "a"), text: "All done.")
        #expect(records(f).map(\.detail) == ["All done."])
        #expect(state(f, "ai:a")?[0] == "ai-said")
    }

    @Test func anAIOutsideAChatProgramIsKnownByTheWorkItTells() {
        let f = feed()
        f.actorsSeen([actor("live:a", "Atlas", work: "Reviewing"), actor("live:b", "Juno")], muted: [])
        #expect(records(f).map(\.id) == ["ai:live:a"])
        #expect(state(f, "ai:live:a") == ["ai-working", "Working", "read", "running"])
        #expect(f.center.unreadCount == 0)
        f.aiSaid(actor("live:a", "Atlas"), text: "Half way.")
        #expect(state(f, "ai:live:a")?[2...] == ["read", "running"], "its words while it works call nobody")
        f.actorsSeen([actor("live:a", "Atlas"), actor("live:b", "Juno")], muted: [])
        #expect(state(f, "ai:live:a") == ["ai-finished", "Done", "new", "settled"])
        #expect(record(f, "ai:live:a")?.detail == "Half way.")
        f.actorsSeen([actor("live:a", "Atlas", work: "Fixing")], muted: [])
        #expect(f.center.unreadCount == 0, "whoever answered it has seen the finish")
    }

    @Test func anAIThatLeavesWhileItWorksIsNotShownAsWorking() {
        let f = feed()
        f.actorsSeen([actor("live:a", "Atlas", work: "Reviewing")], muted: [])
        f.actorsSeen([], muted: [])
        #expect(state(f, "ai:live:a") == ["ai-idle", "Idle now", "read", "settled"])
        f.aisAtWork([work("b")])
        f.aisAtWork([])
        #expect(state(f, "ai:b") == ["ai-idle", "Idle now", "read", "settled"])
    }

    @Test func aMutedAIGetsQuietRows() {
        let f = feed()
        f.actorsSeen([actor("mcp_1", "Atlas", session: "a")], muted: ["atlas"])
        f.aisAtWork([work("a", state: "finished")])
        #expect(record(f, "ai:a")?.quiet == true)
        #expect(f.center.unreadCount == 0)
    }

    // MARK: - Questions, words and files

    @Test func aQuestionComesBeforeTheNextActivityUpdate() {
        let f = feed()
        f.actorsSeen([actor("mcp_1", "Atlas", session: "a", work: "Running the tests")], muted: [])
        f.decisionsPending([.init(id: "pick", title: "Which cut?", madeBy: "Atlas")])
        #expect(record(f, "ai:a")?.detail == "", "the previous task is cleared in the notification list")
        #expect(state(f, "ai:a")?[1] == "Which cut?")
        f.aisAtWork([work("a")])
        #expect(state(f, "ai:a")?[1] == "Which cut?")
        f.decisionsPending([])
        #expect(state(f, "ai:a")?[1] == "Running tests")
    }

    @Test func theAskersIDWinsOverASharedName() {
        let f = feed()
        let a = actor("first", "Atlas"), b = actor("second", "ATLAS")
        f.actorsSeen([a, b], muted: [])
        f.decisionsPending([.init(id: "pick", title: "Which?", madeBy: "Atlas", workerID: " second ")])
        #expect(record(f, "needs:pick")?.face?.id == b.id)
        #expect(record(f, "ai:first") == nil)
        f.decisionsPending([.init(id: "other", title: "Where?", madeBy: "atlas")])
        #expect(record(f, "needs:other")?.face?.id == nil)
        f.actorsSeen([b], muted: [])
        #expect(record(f, "needs:other")?.face?.id == b.id)
        f.actorsSeen([b], muted: [], roster: [a, b])
        #expect(record(f, "needs:other")?.face == nil)
        #expect(state(f, "ai:second")?.first != "ai-needs-you")
        f.answerNotTaken("other", stillAsked: false)
        f.actorsSeen([b], muted: [])
        #expect(record(f, "needs:other")?.actions.isEmpty == true)
    }

    @Test func aQuestionShowsWhoAsksAndCountsOnce() {
        let f = feed()
        f.actorsSeen([actor("mcp_1", "Atlas", session: "a")], muted: [])
        f.decisionsPending([decision("d1", worker: "mcp_1"), decision("d2"), decision("d3", name: "Kestrel")])
        f.aisAtWork([work("a", state: "needs-you", say: "Needs you")])
        #expect(record(f, "needs:d1")?.face?.id == "mcp_1")
        #expect(record(f, "needs:d1")?.actions.map(\.label) == ["Yes"])
        #expect(record(f, "needs:d2")?.kind == "needs-you")
        #expect(record(f, "needs:d3")?.kind == "ai-needs-you")
        #expect(state(f, "ai:a") == ["ai-needs-you", "Ship?", "read", "settled"], "its question already has a row")
        #expect(f.center.unreadCount == 3)
        f.aisAtWork([work("b", state: "needs-you", say: "Needs you")])
        #expect(state(f, "ai:b")?[2] == "new", "a question asked in its own chat")
    }

    @Test func aQuestionThatIsAnsweredOrGoneIsRead() {
        let f = feed()
        f.decisionsPending([decision("d1")])
        f.decisionsPending([decision("d1")])
        #expect(f.center.unreadCount == 1)
        f.decisionsPending([])
        #expect(record(f, "needs:d1")?.detail == "Done")
        #expect(record(f, "needs:d1")?.actions.isEmpty == true)
        #expect(f.center.unreadCount == 0)
    }

    @Test func anAnswerThatWasNotTakenSaysSo() {
        let f = feed()
        f.decisionsPending([decision("d1"), decision("d2")])
        f.answerNotTaken("d1", stillAsked: true)
        f.decisionsPending([decision("d1"), decision("d2")])
        #expect(record(f, "needs:d1")?.chips.map(\.text) == ["That did not go through. Try again."])
        #expect(record(f, "needs:d1")?.actions.count == 1)
        f.answerNotTaken("d2", stillAsked: false)
        #expect(record(f, "needs:d2")?.detail == "Already answered, or out of time")
        #expect(record(f, "needs:d2")?.actions.isEmpty == true)
    }

    @Test func aPersonsWordsAndAFileHaveTheirRows() {
        let f = feed()
        f.actorsSeen([actor("actor:ren", "Ren")], muted: [])
        f.personSaid(id: "person:sam", name: "Sam", provider: nil, text: "Hi there")
        f.personSaid(id: "person:sam", name: "Sam", provider: nil, text: "One more")
        #expect(f.center.rows.map(\.count) == [2])
        #expect(records(f).allSatisfy { $0.kind == "person-message" && $0.actions.map(\.label) == ["Reply"] })
        f.dropsInbox([drop("x1", from: "actor:ren")])
        #expect(record(f, "drop:x1")?.title == "Ren")
        #expect(f.center.unreadCount == 2)
        f.dropsInbox([])
        #expect(record(f, "drop:x1")?.detail == "Done")
        #expect(f.center.unreadCount == 1)
    }

    // MARK: - A restart, the limit and the file

    @Test func afterARestartEverythingThatIsOverCloses() throws {
        let disk = Disk()
        let f = feed(disk: disk)
        f.decisionsPending([decision("d1"), decision("d2")])
        f.aisAtWork([work("a"), work("b", state: "needs-you"), work("c", state: "finished")])
        f.dropsInbox([drop("x1", from: "actor:ren")])
        #expect(records(f).count == 6)

        let again = feed(disk: disk)
        #expect(record(again, "ai:a") == nil, "who works is told again")
        again.actorsSeen([], muted: [])
        #expect(state(again, "ai:b")?[0] == "ai-needs-you", "nothing closes before the service has answered")
        #expect(record(again, "needs:d1")?.actions.count == 1)
        again.decisionsPending([decision("d2")])
        again.aisAtWork([])
        again.dropsInbox([])
        #expect(record(again, "needs:d1")?.detail == "Done")
        #expect(record(again, "needs:d2")?.actions.count == 1)
        #expect(state(again, "ai:b") == ["ai-idle", "Idle now", "read", "settled"])
        #expect(state(again, "ai:c")?[0] == "ai-finished", "a finish nobody has read is still news")
        #expect(record(again, "drop:x1")?.detail == "Done")
        #expect(again.center.unreadCount == 2)
    }

    @Test func aThousandMessagesStayUnderTheLimit() {
        let f = feed()
        for n in 0..<1000 { f.personSaid(id: "person:p\(n)", name: "Person \(n)", provider: nil, text: "hello \(n)") }
        #expect(f.center.rows.count == NoticeFeed.limit)
    }

    @Test func aBrokenSavedFileIsKeptUntilItIsMovedAside() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("notice-feed-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("notices.json")
        try Data("[{ broken".utf8).write(to: url)
        let store = NoticeStore(url: url)
        let f = NoticeFeed(load: { store.load() }, save: { store.save($0) })
        #expect(f.center.rows.isEmpty)
        #expect(try String(contentsOf: url, encoding: .utf8) == "[{ broken")
        f.personSaid(id: "person:sam", name: "Sam", provider: nil, text: "hi")
        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(names.contains { $0.hasPrefix("notices-unreadable-") })
        #expect((try? JSONSerialization.jsonObject(with: Data(contentsOf: url))) != nil)
    }

    @Test func outsideTheRunningAppTheListTouchesNoFile() {
        let file = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".xdive/notices.json")
        let before = try? Data(contentsOf: file)
        NoticeFeed.shared.personSaid(id: "person:sam", name: "Sam", provider: nil, text: "hi")
        #expect((try? Data(contentsOf: file)) == before)
    }
}

extension NoticeFeedTests {
    @Test func aPrivateReplyShowsItsWholeTextOnlyAfterReadIt() throws {
        var saved: Data?
        let feed = NoticeFeed(save: { saved = $0 })
        let replies = [["id": "pending", "name": "Robin", "why": "The output disconnected."]]
        let row = { feed.center.rows.flatMap(\.members).first { $0.id == "private-reply:pending" } }
        feed.privateReplies(replies)
        let waiting = try #require(row())
        #expect(waiting.actions.map(\.id) == ["read", "play", "discard"])
        #expect(waiting.about == "pending")
        #expect(waiting.title == "Robin has a private reply")
        #expect(waiting.detail == "The output disconnected.")
        #expect(waiting.expandedText == nil)
        let words = String(repeating: "A long private reply.\n", count: 180)
        feed.showPrivateReply("pending", text: words)
        feed.privateReplies(replies)
        #expect(row()?.expandedText == words)
        #expect(row()?.detail == waiting.detail)
        #expect(row()?.actions.map(\.id) == ["play", "discard"])
        feed.hidePrivateReplies()
        #expect(row()?.expandedText == nil)
        #expect(row()?.detail == waiting.detail)
        #expect(row()?.actions.map(\.id) == ["read", "play", "discard"])
        feed.privateReplies(replies)
        #expect(row()?.expandedText == nil)
        #expect(row()?.actions.map(\.id) == ["read", "play", "discard"])
        #expect(saved == nil)
        feed.privateReplies([])
        #expect(row() == nil)
    }
}
