import AppKit
import ScreenLookMacChrome
import SwiftUI
import Testing
@testable import XdiveApp
@testable import XdiveClient
import XdiveCore

/// The steps after the film: each goes on when it really happened. On the stage they are big words, beside something xdive's own
/// cursor says them: it flies out of its icon and stands beside what it means.
@Suite(.serialized) @MainActor struct FirstMinuteGuideTests {
    private let world = SampleFirstMinute()
    private let look: FirstMinuteLook = MacLook.current.rows()

    /// It stands at this beat, and the clock shows 0.
    private func guide(at beat: FirstMinute.Beat, onStage: Bool = false) -> FirstMinuteGuide {
        let guide = FirstMinuteGuide(world: world, saved: beat.rawValue)
        if onStage { guide.stage = CGRect(x: 0, y: 0, width: 1470, height: 956) }
        guide.begin(now: 0)
        SampleFirstMinute.arrive(guide)
        return guide
    }

    private func somebodyComes(at place: CGRect = CGRect(x: 420, y: 330, width: 190, height: 60)) {
        world.somebody = AIHere(actorId: "juno", appId: "claude-code", name: "Juno", app: "Claude Code", says: "Hi Sam!", at: place)
        world.facts.somebodyIsHere = true
    }

    private func until(_ isTrue: () -> Bool) async throws {
        for _ in 0..<1000 where !isTrue() { try await Task.sleep(for: .milliseconds(5)) }
        try #require(isTrue())
    }

    // MARK: How it comes and goes

    @Test func itFliesOutOfItsIconAndSpeaksWhenItIsThere() throws {
        let guide = FirstMinuteGuide(world: world), icon = try #require(world.icon)
        var moves = 0
        guide.pointer.onMove = { moves += 1 }
        guide.begin(now: 0)
        #expect(guide.pointer.isHere && moves == 1)
        if !Theme.Motion.reduce {
            #expect(guide.pointer.glide.current == CGPoint(x: icon.midX, y: icon.midY))
            #expect(guide.card == nil, "first there, then the words")
        }
        SampleFirstMinute.arrive(guide)
        #expect(guide.card?.id == "hello")
        #expect(guide.card?.words.title == "Look who’s on your Mac." && guide.card?.isOnStage == false)
        #expect(guide.pointer.glide.current == guide.pointer.glide.target)
        #expect(world.screens[0].free.contains(guide.pointer.glide.current))
        #expect(world.did.isEmpty, "nothing is done before you say so")
    }

    /// It says where it lives, gives them time to read that, and goes there by itself. Nothing is left to press.
    @Test func whenAllIsSaidItGoesHomeIntoItsIcon() throws {
        world.facts = .init(agreed: true, hands: true, eyes: true)
        let guide = guide(at: .bye), icon = try #require(world.icon), then = 1 + look.seconds.bye
        var ended = 0, heard: [String] = []
        guide.onEnd = { ended += 1 }
        guide.onHome = { heard.append("home") }
        for now in [1, then - 0.5] {
            guide.look(now: now)
            #expect(guide.card?.id == "bye" && guide.card?.words.press == nil && guide.card?.words.later == nil)
        }
        guide.look(now: then + 0.5)
        #expect(guide.minute.beat == nil && guide.card == nil && ended == 0 && heard == ["home"], "it is heard on its way")
        SampleFirstMinute.arrive(guide, from: then + 0.5)
        #expect(ended == 1 && !guide.pointer.isHere)
        #expect(guide.pointer.glide.current == CGPoint(x: icon.midX, y: icon.midY))
        #expect(world.did == ["remember nothing"], "and nothing was switched on for them")
        guide.look(now: 99)
        #expect(ended == 1 && guide.card == nil)
    }

    @Test func itStaysWhereYouPutIt() {
        world.here = world.here.map { var app = $0; app.isIn = true; return app }
        let guide = guide(at: .hello)
        guide.pointer.moved(to: CGPoint(x: 300, y: 400))
        guide.look(now: 1)
        #expect(guide.pointer.glide.target == CGPoint(x: 300, y: 400) && guide.card?.id == "hello-ready")
        guide.press()  // the next card is there too
        SampleFirstMinute.arrive(guide, from: 1)
        #expect(guide.pointer.glide.current == CGPoint(x: 300, y: 400) && guide.card?.id == "call")
    }

    @Test func itMakesRoomForYourPopover() {
        let guide = guide(at: .hello), home = guide.pointer.glide.current
        world.popover = CGRect(x: 1013, y: 33, width: 364, height: 520)
        guide.look(now: 1)
        SampleFirstMinute.arrive(guide, from: 1)
        #expect(guide.pointer.glide.current.x + 300 < 1013 && guide.card?.id == "hello")
        world.popover = nil
        guide.look(now: 3)
        SampleFirstMinute.arrive(guide, from: 3)
        #expect(guide.pointer.glide.current == home)
    }

    // MARK: Your AIs

    @Test func yourAppsComeOneByOneAndTheOnesYouLeaveOutDont() async throws {
        let guide = guide(at: .hello), apps = guide.apps
        try #require(apps.count == 3)
        #expect(guide.card?.shows == .apps)
        var heard: [String] = []
        guide.onSign = { heard.append("\($0) \($1)") }
        guide.leave(apps[1])
        #expect(guide.leftOut == [apps[1].id] && heard == ["\(apps[1].id) pressed"])
        guide.press()
        try await until { guide.minute.beat != .hello }
        #expect(world.did == ["voice", "join \(apps[0].id)", "join \(apps[2].id)", "remember call"])
        #expect(guide.joined == [apps[0].id, apps[2].id])
    }

    /// It uses some of what they pay for, so it takes their yes: "later" and Esc start nobody, also when an app has xdive already.
    @Test func laterStartsNobody() async throws {
        world.here = world.here.map { var app = $0; app.isIn = true; return app }
        world.starts = world.here.map(\.id)
        let later = guide(at: .hello)
        later.pointer.onLater?()
        try await Task.sleep(for: .milliseconds(30))
        #expect(world.did == ["remember hands"] && later.minute.beat == .hands)
        world.forget()
        let yes = guide(at: .hello)
        yes.press()
        try await until { world.did.contains { $0.hasPrefix("call ") } }
        #expect(world.did == ["voice", "remember call", "call \(world.here[0].id)"])
    }

    /// They come in one after another. What stands there meanwhile is still what they pressed.
    @Test func theWordsStayWhileOneAfterAnotherComesIn() async throws {
        let guide = guide(at: .hello, onStage: true), said = try #require(guide.card?.words)
        guide.press()
        var seen: Set<Int> = []
        for _ in 0..<800 where guide.minute.beat == .hello {
            guide.look(now: 1)
            if guide.minute.beat == .hello { #expect(guide.card?.words == said, "\(guide.joined.count) are in") }
            seen.insert(guide.joined.count)
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(guide.minute.beat == .call && seen.isSuperset(of: [1, 2]))
    }

    /// Esc while they come in is one step on, not two, and whoever they wanted here still comes.
    @Test(arguments: [false, true]) func laterWhileTheyComeInIsOneStepOn(lastPause: Bool) async throws {
        let guide = guide(at: .hello, onStage: true)
        guide.press()
        if lastPause {
            try await until { guide.joined.count == guide.apps.count }
            try await Task.sleep(for: .seconds(look.seconds.comes + look.seconds.all / 2))
        } else {
            try await until { !guide.joined.isEmpty }
        }
        try #require(guide.minute.beat == .hello && guide.isBusy)
        guide.goOn()
        #expect(guide.minute.beat == .call && guide.isBusy == !lastPause)
        if lastPause {
            guide.press()
            #expect(world.did.last == "copy")
            try await Task.sleep(for: .seconds(look.seconds.all))
        } else {
            try await until { !guide.isBusy }
        }
        #expect(guide.minute.beat == .call && guide.joined.count == 3)
    }

    @Test func whatWentWrongIsSaidAndOnlyThatIsTriedAgain() async throws {
        let guide = guide(at: .hello), broken = guide.apps[1]
        world.troubles = [broken.id: "\(broken.name): its settings are locked."]
        guide.press()
        try await until { guide.card?.words.text == "\(broken.name): its settings are locked." && !guide.isBusy }
        #expect(guide.minute.beat == .hello)
        world.troubles = [:]
        guide.press()
        try await until { guide.minute.beat != .hello }
        #expect(world.did.suffix(2) == ["join \(broken.id)", "remember call"])
        #expect(guide.joined.count == 3)
    }

    @Test func whenNobodyIsAtWorkItWaitsForTheOneYouCall() {
        let guide = guide(at: .call)
        guide.press()
        #expect(world.did == ["copy"] && guide.card?.id == "call-on")
        guide.look(now: 30)
        #expect(guide.card?.id == "call-on")
        somebodyComes()
        guide.look(now: 31)
        SampleFirstMinute.arrive(guide, from: 31)
        #expect(guide.card?.words.title == "That’s Juno, your Claude Code.")
    }

    @Test func itSaysWhereTheLineCanBePasted() {
        func text(_ apps: [String], _ knowMe: Bool = true) -> String {
            world.chats = (apps.map { AIApp(HarnessDefinition(id: $0, name: $0, category: "app")) }, knowMe)
            return guide(at: .call).card?.words.text ?? ""
        }
        #expect(text(["Claude Code"]).hasPrefix("Paste one line into a chat in Claude Code, and"))
        #expect(text(["Claude Code", "Codex", "Cursor", "Pi"]).hasPrefix("Paste one line into a chat in Claude Code, Codex or Cursor, and"))
        #expect(text([]).hasPrefix("Paste one line into a chat with your AI, and"))
        #expect(text(["Claude Desktop"], false).hasPrefix("Quit Claude Desktop and open it again, so it knows me. "))
    }

    /// They see who is there, and one button brings them in. Nothing about tools or megabytes stands under it.
    @Test func whoIsOnTheirMacNeedsNoExplaining() throws {
        var card = try #require(guide(at: .hello).card)
        #expect(card.id == "hello" && card.words.text == nil && card.words.press == "Bring them here")
        world.here = world.here.map { var app = $0; app.isIn = true; return app }
        card = try #require(guide(at: .hello).card)
        #expect(card.id == "hello-ready" && card.words.text == nil)
    }

    /// Whoever has no AI yet chooses their first one on the stage. Its maker's page opens, it's their desktop again, and xdive waits.
    @Test func whoeverHasNoAIYetGoesAndGetsTheirFirst() throws {
        world.here = []
        let guide = guide(at: .hello), card = try #require(guide.card)
        #expect(card.id == "hello-none" && card.shows == .apps && card.words.title.contains("Sam"))
        #expect(guide.apps.map(\.id) == guide.look.firsts.map(\.id) && guide.first?.id == "claude-code" && card.words.press == "Get Claude")
        guide.leave(guide.apps[1])
        #expect(guide.first?.id == "codex" && guide.leftOut.isEmpty && guide.card?.words.press == "Get Codex", "one comes first, and the others only wait")
        guide.press()
        #expect(world.did.contains("get codex") && !world.did.contains { $0.hasPrefix("join") || $0.hasPrefix("call ") })
        #expect(guide.minute.beat == .bye)
        guide.stage = nil  // the lights are up
        SampleFirstMinute.arrive(guide, from: 1)
        let last = try #require(guide.card)
        #expect(last.id == "bye-get" && !last.isOnStage && last.words.text?.contains("Codex") == true && last.words.press == nil)
        // "Later" goes on as it does for everybody.
        world.here = []
        let later = self.guide(at: .hello)
        later.goOn()
        #expect(later.minute.beat != .hello && later.minute.beat != .bye)
    }

    /// An AI wants to do something only they can allow. It asks in the light, and then the step goes on where it was.
    @Test func anAIAsksInTheLight() throws {
        somebodyComes()
        let guide = guide(at: .hi, onStage: true), before = guide.card?.id
        world.asks = Asked(id: "one", words: "Juno wants to list files in Downloads.", exactly: "ls ~/Downloads/{who}")
        guide.look(now: 1)
        let card = try #require(guide.card)
        #expect(card.isOnStage && card.words.title == "Juno wants to list files in Downloads." && card.words.press == "Allow" && card.words.later == "No")
        #expect(card.words.text == "ls ~/Downloads/{who}", "word for word: nothing in it is filled in")
        guide.press(returnKey: true)
        #expect(world.asks != nil, "Return was still on its way from what they wrote")
        guide.press()
        #expect(world.did.contains("allowed: one") && guide.card?.id == before && guide.minute.beat == .hi)
        world.asks = Asked(id: "two", words: "Juno wants to search the web.")
        guide.look(now: 2)
        // Another one takes its place, in the same words. Whoever presses now has read the second one.
        world.asks = Asked(id: "three", words: "Juno wants to search the web.")
        #expect(guide.card?.key == "two")
        guide.later()
        #expect(world.did.contains("not allowed: two"), "the answer names the question that stood there")
        world.asks = Asked(id: "four", words: "Juno wants to search the web.")
        guide.look(now: 3)
        guide.later()
        #expect(world.did.contains("not allowed: four") && guide.card?.id == before && guide.minute.beat == .hi, "a no to it is no Later to the step")
        // Too long to be read in big words: then it stands on the small card, where it scrolls, and the step stays.
        world.asks = Asked(id: "five", words: "Juno wants to tidy up.", exactly: String(repeating: "rm ~/Downloads/old.zip\n", count: 9))
        guide.look(now: 4)
        #expect(!world.asksOnStage && guide.card?.id == before)
        world.asks = nil
        guide.look(now: 5)
        // Without the stage it stands on the small card, as it does from tomorrow on.
        #expect(world.asksOnStage)
        guide.stage = nil
        world.asks = Asked(id: "six", words: "Juno wants to search the web.")
        guide.look(now: 6)
        #expect(!world.asksOnStage && guide.card?.id != card.id)
    }

    /// It is here. xdive says so by day, beside its icon, and the stage only opens when they want it.
    @Test func theFirstAIIsHere() throws {
        func comes() -> (guide: FirstMinuteGuide, starts: () -> Int) {
            let guide = FirstMinuteGuide(world: world, saved: FirstMinuteGuide.here)
            var starts = 0
            guide.onStart = { starts += 1 }
            guide.begin(now: 0)
            SampleFirstMinute.arrive(guide)
            return (guide, { starts })
        }
        let (guide, starts) = comes(), card = try #require(guide.card)
        #expect(card.id == "hello-here" && !card.isOnStage && !guide.isLit(.hello) && card.words.title == "\(world.here[0].name) is here.")
        guide.press()
        #expect(starts() == 1 && guide.minute.beat == .hello && !world.did.contains { $0.hasPrefix("join") }, "it comes over on the stage, not here")
        let (later, never) = comes()
        later.goOn()
        SampleFirstMinute.arrive(later, from: 1)
        #expect(never() == 0 && later.minute.beat == .bye && later.card?.id == "bye")
    }

    @Test func itStandsBesideThemAndGoesAlongWhenTheyMove() {
        somebodyComes()
        let guide = guide(at: .hi), first = guide.pointer.glide.current
        #expect(first.x > 610 && abs(first.y - 360) < 1 && !guide.pointer.onLeft)
        somebodyComes(at: CGRect(x: 450, y: 330, width: 190, height: 60))
        guide.look(now: 1)
        #expect(guide.card?.id == "hi" && guide.pointer.glide.target.x == first.x + 30, "a little: it goes along and keeps talking")
        SampleFirstMinute.arrive(guide, from: 1)
        somebodyComes(at: CGRect(x: 1300, y: 600, width: 150, height: 60))
        guide.look(now: 2)
        if !Theme.Motion.reduce { #expect(guide.card == nil, "far: it flies there first") }
        SampleFirstMinute.arrive(guide, from: 2)
        #expect(guide.card?.id == "hi" && guide.pointer.onLeft, "at the edge its card hangs to the left")
        #expect(world.screens[0].free.contains(guide.pointer.glide.current))
    }

    @Test func aMessageOfYoursCountsAlsoWhenTheyAreGoneMeanwhile() {
        somebodyComes()
        let guide = guide(at: .hi)
        world.isWriting = true
        guide.look(now: 1)
        #expect(guide.card == nil, "you write: it is quiet")
        (world.somebody, world.facts.somebodyIsHere) = (nil, false)
        guide.look(now: 60)
        #expect(guide.minute.beat == .hi)
        guide.said(to: "Juno", id: "juno")
        world.isWriting = false
        guide.look(now: 60)
        #expect(guide.card?.words.title == "Juno got your message.")
        guide.look(now: 300)
        #expect(guide.minute.beat == .hi && guide.card?.id == "hi-done", "an answer may still come, and nobody is rushed")
    }

    @Test func theirAnswerIsWhatItIsAboutAndItGoesOnWhenYouSaySo() {
        somebodyComes()
        let guide = guide(at: .hi)
        guide.said(to: "Juno", id: "juno")
        guide.look(now: 5)
        #expect(guide.card?.id == "hi-done", "what stood there before is no answer")
        world.somebody?.says = "Nice to meet you."
        guide.look(now: 6)
        #expect(guide.card?.id == "hi-answered")
        world.somebody?.says = nil
        guide.look(now: 90)
        #expect(guide.minute.beat == .hi && guide.card?.id == "hi-answered")
        world.isWriting = true
        guide.look(now: 91)
        #expect(guide.card == nil, "you write once more")
        guide.said(to: "Juno", id: "juno")
        world.isWriting = false
        guide.look(now: 92)
        #expect(guide.card?.id == "hi-done")
        guide.press()
        #expect(guide.minute.beat == .hands)
    }

    /// On the stage they write on their own card. It flies over, and what didn't go out stands there again.
    @Test func whatTheyWriteOnTheirCardFliesOverToThem() async throws {
        somebodyComes()
        let guide = guide(at: .hi, onStage: true)
        #expect(guide.card?.shows == .talk && guide.card?.words.text == nil && guide.face(size: 2.4) != nil)
        guide.draft = "   "
        guide.write()
        #expect(guide.flies == nil && !guide.hasDraft, "nothing is written yet")
        world.goesOut = false
        guide.draft = " Hi! What are we doing today? "
        guide.write()
        #expect(guide.flies == "Hi! What are we doing today?")
        try await until { guide.flies == nil }
        #expect(guide.hasDraft && guide.card?.id == "hi" && world.did.contains("write Hi! What are we doing today?"))
        world.goesOut = true
        guide.write()
        try await until { guide.flies == nil }
        #expect(guide.draft.isEmpty)
        guide.said(to: "Juno", id: "juno")
        world.somebody?.says = "Whatever you like."
        guide.look(now: 1)
        #expect(guide.card?.id == "hi-answered" && guide.card?.shows == .talk, "and they can write back")
    }

    @Test(arguments: [false, true]) func onlyTheAIThereAtReturnCanGetTheMessage(stays: Bool) async throws {
        somebodyComes()
        let guide = guide(at: .hi, onStage: true)
        let words = " Hi! "
        guide.draft = words
        guide.press(returnKey: true)
        try #require(guide.flies == "Hi!")
        // Another AI with the same name takes its place while the words are on their way.
        world.somebody?.actorId = "other"
        if stays { world.others = ["juno"] }
        guide.look(now: 1)
        try await until { guide.flies == nil }
        if stays {
            #expect(world.recipient == "juno" && guide.draft.isEmpty)
        } else {
            #expect(world.recipient == nil && world.did.isEmpty && guide.draft == words)
        }
    }

    @Test func aFailedSendAfterGoingOnBringsTheWordsBack() async throws {
        somebodyComes()
        let guide = guide(at: .hi, onStage: true)
        world.goesOut = false
        guide.draft = " Hello! "
        guide.write()
        guide.goOn()
        try await until { self.world.did.contains("write Hello!") && guide.flies == nil && guide.hasDraft }
        #expect(guide.minute.beat == .hi && guide.card?.shows == .talk && guide.draft == " Hello! ")
        world.goesOut = true
        guide.write()
        try await until { guide.flies == nil }
        #expect(guide.draft.isEmpty && world.recipient == "juno")
    }

    @Test func aDraftOnlyTakesReturnOnItsOwnCard() async throws {
        somebodyComes()
        let guide = guide(at: .hi, onStage: true)
        guide.draft = "Hi!"
        try #require(guide.hasDraft)
        guide.write()
        guide.goOn()
        #expect(guide.minute.beat == .hands && guide.draft.isEmpty && guide.flies == nil)
        guide.draft = "Hi!"  // Even a late edit from the old field cannot take Return.
        #expect(!guide.hasDraft)
        guide.press(returnKey: true)
        #expect(world.did.last == "ask hands")
        try await until { world.recipient != nil }
        #expect(world.recipient == "juno" && guide.minute.beat == .hands, "sent is sent, and it goes on all the same")
    }

    /// "Got it." is an answer, the second time too.
    @Test func theSameWordsAgainAreAnAnswer() {
        somebodyComes()
        let guide = guide(at: .hi, onStage: true)
        for time in [10.0, 20] {
            guide.said(to: "Juno", id: "juno")
            guide.look(now: time)
            #expect(guide.card?.id == "hi-done", "what stood there before is no answer")
            world.somebody?.says = "Got it."
            world.somebody?.saidAt = time + 1
            guide.look(now: time + 1)
            #expect(guide.card?.id == "hi-answered")
        }
    }

    /// Another AI can come and say something while they wait. That isn't the answer to what they wrote.
    @Test func onlyWhoTheyWroteToCanAnswer() {
        somebodyComes()
        let guide = guide(at: .hi, onStage: true)
        guide.said(to: "Juno", id: "juno")
        func somebody(_ id: String, _ name: String, says words: String) {
            world.somebody?.actorId = id
            world.somebody?.name = name
            world.somebody?.says = words
        }
        somebody("other", "Codex", says: "Hello from me, too!")
        guide.look(now: 1)
        #expect(guide.card?.id == "hi-done")
        somebody("juno", "Juno", says: "Let's go!")
        guide.look(now: 2)
        #expect(guide.card?.id == "hi-answered")
    }

    @Test func youNeedNotWaitForTheAnswer() {
        somebodyComes()
        let guide = guide(at: .hi)
        guide.said(to: "Juno", id: "juno")
        guide.press()
        #expect(guide.minute.beat == .hands)
    }

    @Test func whoWentWithoutAWordIsNotWaitedFor() {
        somebodyComes()
        let guide = guide(at: .hi)
        guide.look(now: 1)
        (world.somebody, world.facts.somebodyIsHere) = (nil, false)
        guide.look(now: 2)
        #expect(guide.minute.beat == .hi, "one whose work just ended was here a moment ago")
        guide.look(now: 2 + look.seconds.stays)
        #expect(guide.minute.beat == .hands)
    }

    // MARK: One comes by itself

    @Test func theBestOneIsStartedAndGreetsYou() async throws {
        world.starts = world.here.map(\.id)
        let first = try #require(world.callable(look.call.apps).first), guide = guide(at: .call)
        #expect(guide.card?.words.title == "\(first.name) is on its way.")
        try await until { world.did == ["call \(first.id)"] }
        var heard: [FirstMinute.Beat] = []
        guide.onDone = { beat, _ in heard.append(beat) }
        somebodyComes()
        guide.look(now: 1)
        SampleFirstMinute.arrive(guide, from: 1)
        #expect(guide.minute.beat == .hi && world.did == ["call \(first.id)", "remember hi"])
        #expect(heard == [.call], "it is heard that they are here")
    }

    @Test func whoCouldNotComeSaysWhyAndTheNextOneIsCalled() async throws {
        world.starts = world.here.prefix(2).map(\.id)
        world.calls = { "\($0.name) is not signed in. Sign in and try again." }
        let able = world.callable(look.call.apps), guide = guide(at: .call)
        try #require(able.count == 2)
        try await until { guide.card?.id == "call-next" }
        #expect(guide.card?.words.title == "\(able[0].name) couldn’t come.")
        #expect(guide.card?.words.text == nil && guide.card?.words.press == "Call \(able[1].name)")
        guide.press()
        #expect(guide.card?.id == "call-comes")
        try await until { guide.card?.id == "call-failed" }
        #expect(guide.card?.words.title == "\(able[1].name) couldn’t come.")
        #expect(guide.card?.words.text == "\(able[1].name) is not signed in. Sign in and try again.")
        world.calls = { _ in nil }
        guide.press()  // it is signed in now
        try await until { world.did == ["call \(able[0].id)", "call \(able[1].id)", "call \(able[0].id)"] }
        #expect(guide.card?.id == "call-comes")
        // It said it was done, and nobody is to be seen.
        guide.look(now: 1)
        guide.look(now: 2 + look.seconds.stays)
        #expect(guide.card?.id == "call-next" && guide.card?.words.press == "Call \(able[1].name)")
        guide.press()
        try await until { world.did.count == 4 }
        guide.look(now: 4 + 2 * look.seconds.stays)
        #expect(guide.card?.id == "call-failed" && guide.card?.words.text == "It started, but it didn’t show up here.")
    }

    /// What one program says to another isn't said to a person.
    @Test func aReasonOnlyAMachineUnderstandsIsNotShown() async throws {
        world.starts = world.here.prefix(1).map(\.id)
        world.calls = { _ in "undeclared-modality:first-minute" }
        let guide = guide(at: .call)
        try await until { guide.card?.id == "call-failed" }
        #expect(guide.card?.words.text == "It didn’t say why.")
    }

    // MARK: On the stage

    @Test func onTheStageTheWordsStandThereAndItsCursorStaysInTheLamp() {
        let guide = guide(at: .hands, onStage: true)
        #expect(guide.card?.isOnStage == true && guide.card?.shows == .hands && !guide.pointer.isHere)
        guide.press()
        world.macWindows = [CGRect(x: 500, y: 200, width: 300, height: 180)]  // macOS asks first
        guide.look(now: 1)
        #expect(guide.card == nil && guide.macWindows.count == 1, "the light is around what macOS asks, and nothing else is said")
        (world.macSwitch, world.macWindows) = (CGRect(x: 900, y: 300, width: 38, height: 22), [CGRect(x: 500, y: 200, width: 480, height: 400)])
        guide.look(now: 2)
        SampleFirstMinute.arrive(guide, from: 2)
        #expect(guide.card?.id == "hands-on" && guide.card?.isOnStage == false && guide.pointer.isHere && guide.pointer.glide.current.x > 938)
        world.facts.hands = true
        (world.macSwitch, world.macWindows) = (nil, [])
        guide.look(now: 3)
        #expect(guide.card?.id == "eyes" && guide.card?.isOnStage == true && !guide.pointer.isHere)
    }

    @Test func whoeverIsHereComesIntoTheLight() {
        somebodyComes()
        let guide = guide(at: .hi, onStage: true)
        guard case .them(let at, let size)? = world.stands else { Issue.record("nobody stands on the stage"); return }
        #expect(at.x == 735 && at.y < 420 && size > 2 && size < 2.7, "as big as the app that was announced there, now that it speaks")
        guide.look(now: 1)
        let covers = guide.somebody ?? .null
        #expect(covers == world.somebody?.at && abs(covers.midX - 735) < 1 && covers.maxY < 956 * 0.645, "all of it is in the light, over the words")
    }

    /// However much they say, your own card stands below it, and the words below that.
    @Test(arguments: [CGSize(width: 1024, height: 768), CGSize(width: 1470, height: 956), CGSize(width: 2560, height: 1440), CGSize(width: 1080, height: 1920)]) func yourCardStandsBelowWhatTheySay(size: CGSize) throws {
        let stage = ShowStage(size: size, pointer: .zero), places = StepsPlaces(stage: stage), ai = try #require(look.lights["hi"]?.ai), cursor: CursorLook = MacLook.current.rows()
        let theirs = cursor.sized(ai.size * stage.unit).card, most = theirs.y + theirs.height + Double(theirs.saysLines) * theirs.says.size * 1.25 + theirs.lineBottom
        let mine = cursor.sized(StepsTalk.size * stage.unit).card
        #expect(ai.y * size.height - most / 2 > size.height * StepsPlaces.lamp && ai.y * size.height + most / 2 < places.talk.y, "\(most)")
        #expect(places.talk.y + mine.y + mine.height < places.words && places.talk.x + mine.x + 310 * StepsTalk.size * stage.unit < size.width)
    }

    /// The stage is for one thing at a time: whoever the step is about, else nobody, and in the end everybody where they live.
    @Test func nobodyWalksAboutOnTheStage() {
        #expect(guide(at: .hello, onStage: true).minute.beat == .hello && world.stands == .nobody)
        somebodyComes()
        #expect(guide(at: .hands, onStage: true).somebody == nil && world.stands == .nobody)
        let hi = self.guide(at: .hi, onStage: true)
        #expect(world.stands != .nobody)
        hi.goOn()
        #expect(hi.minute.beat == .hands && world.stands == .nobody, "whoever stood there goes at once, and not in front of what comes")
        world.facts = .init(somebodyIsHere: true, agreed: true, hands: true, eyes: true, hasVoices: true)
        let guide = guide(at: .voice, onStage: true)
        guard case .them(let at, let size)? = world.stands else { Issue.record("whoever gets a voice is there"); return }
        #expect(at.y < 956 * 0.25 && size < 2, "over the voices, and it says what you hear")
        guide.stage = nil
        #expect(world.stands == nil)
    }

    /// Green when it said hi, green when it shows how it clicks.
    @Test func whatComesAfterTheyMetIsShownWithItsCursor() {
        somebodyComes()
        world.somebody?.colour = "#12A150"
        let guide = guide(at: .hi, onStage: true)
        world.somebody = nil
        guide.goOn()
        #expect(guide.minute.beat == .hands && guide.met?.colour == "#12A150")
    }

    @Test func youHearAVoiceInTheirOwnWordsAndTheOneYouTakeStays() async throws {
        world.facts = .init(agreed: true, hands: true, eyes: true, hasVoices: true)
        somebodyComes()
        let guide = guide(at: .voice, onStage: true)
        #expect(guide.card?.words.title == "How should Juno sound?" && guide.card?.shows == .voices)
        #expect(guide.card?.words.text == look.cards["voice"]?.text)
        guide.hear(voice: look.voices[2].id)
        #expect(guide.card?.words.text == "“Hi Sam. How do I sound?”", "it is there to read, too")
        try await until { guide.speaks == nil }
        #expect(world.did.contains("say Hi Sam. How do I sound? in \(look.voices[2].id)") && guide.voice == look.voices[2].id)
        guide.press()
        #expect(world.did.contains("keep \(look.voices[2].id)") && guide.minute.beat == .you)
    }

    @Test func theBellsAndTheVoiceBelongToTheirStep() async throws {
        let silent = ShowSound { _ in nil }
        let keyOnly = ShowSound { _ in nil }
        let first = guide(at: .hands, onStage: true)
        ShowTheatre.answer(on: first, sound: silent, bell: 0, isCalm: false)
        first.goOn()
        let second = guide(at: .hands, onStage: true)
        ShowTheatre.answer(on: second, sound: keyOnly, bell: 0, isCalm: false)
        try await until { keyOnly.heardUntil > 0 }
        let key = keyOnly.heardUntil
        second.goOn()
        try await Task.sleep(for: .seconds(StepsHands.glad))
        #expect(silent.heardUntil == 0 && keyOnly.heardUntil == key)

        world.facts = .init(agreed: true, hands: true, eyes: true, hasVoices: true)
        world.sample = { [look] in try? await Task.sleep(for: .seconds(look.seconds.stays)) }
        let voice = guide(at: .voice, onStage: true)
        voice.hear(voice: look.voices[0].id)
        try await until { world.did.last?.hasPrefix("say ") == true }
        voice.goOn()
        #expect(voice.speaks == nil && world.did.suffix(2) == ["stop sample", "remember you"])
    }

    @Test func theyCallYouWhatYouWrote() {
        let guide = guide(at: .you, onStage: true)
        #expect(guide.name == "Sam" && guide.card?.shows == .name)
        guide.name = "  Sammy "
        guide.press()
        #expect(world.did.first == "called Sammy" && guide.card?.words.title == "The stage is yours, Sammy." && guide.card?.shows == .everybody, "and there they stand, with everybody who came in")
    }

    @Test func theLightsGoUpAndThenItStandsAtItsIcon() throws {
        world.facts = .init(agreed: true, hands: true, eyes: true)
        let guide = guide(at: .ready, onStage: true)
        var day = 0
        guide.onReady = { day += 1 }
        guide.press()
        #expect(day == 1 && guide.minute.beat == .round && !guide.pointer.isHere, "while it gets light nobody speaks")
    }

    @Test(arguments: [FirstMinute.Beat.hello, .hands, .voice]) func whoHasEnoughHasTheirDesktopBackAtOnce(at beat: FirstMinute.Beat) {
        let guide = guide(at: beat, onStage: true)
        var day = 0, last = 0
        guide.onReady = { day += 1 }
        guide.onLast = { last += 1 }
        guide.leave()
        #expect(day == 1 && guide.minute.beat == .bye && guide.card == nil && !guide.pointer.isHere && last == 0)
        guide.stage = nil
        SampleFirstMinute.arrive(guide, from: 1)
        #expect(guide.card?.id == "bye" && guide.pointer.isHere && last == 1, "its last words are heard, too")
    }

    @Test func theLightGoesWhereTheTalkIsAndAtTheEndItIsDay() throws {
        let file = try #require(Bundle.xdiveClient.file("show.json", in: "mac-look-app")), show = try JSONDecoder().decode(Show.self, from: Data(contentsOf: file))
        let stage = ShowStage(size: CGSize(width: 1470, height: 956), pointer: .zero), places = StepsPlaces(stage: stage), film = ShowNow(show, at: show.ends, on: stage, name: ""), home = CGPoint(x: 1200, y: 14)
        somebodyComes()
        let guide = guide(at: .hi, onStage: true), goal = StepsLight.Goal(guide, after: film, show, places, at: 0) { $0 }
        let there = try #require(world.somebody.map { CGPoint(x: $0.at.midX, y: $0.at.midY) })
        #expect(goal.light.on == there && abs(there.x - 735) < 1 && goal.lit.isEmpty, "whoever is here comes into the light, wherever they were before")
        var light = StepsLight(after: film, isLit: false)
        #expect(light.light.dark == 0 && light.mark.seen == 0 && light.daylight == 0, "steps start with zero ground daylight so the film handoff never snaps")
        for at in 1...240 { light.go(to: goal, at: Double(at) / 60, by: 1 / 60, home: home, unit: stage.unit) }
        #expect(abs(light.light.dark - goal.light.dark) < 0.01 && hypot(light.light.on.x - there.x, light.light.on.y - there.y) < 1 && light.mark.seen > 0.99 && light.daylight > 0.98)
        light.rise(at: 4)
        var sawMorph = false
        for at in 241...(240 + Int(StepsLight.day * 60) + 1) {
            light.go(to: goal, at: Double(at) / 60, by: 1 / 60, home: home, unit: stage.unit)
            if light.markBlend > 0.5 && light.mark.seen > 0.5 { sawMorph = true }
        }
        #expect(sawMorph, "flying home into the menu bar morphs the painted trio into the canonical faceless mark")
        #expect(light.light.dark < 0.01 && light.soft.share < 0.01 && light.mark.seen == 0 && light.daylight < 0.01 && hypot(light.mark.at.x - home.x, light.mark.at.y - home.y) < 1, "the mark is in its icon, and the desktop is as it was")

        // Reduce Motion: rising fades the mark calmly in place instead of flying across the screen.
        var calm = StepsLight(after: film, isLit: true, isCalm: true)
        for at in 1...60 { calm.go(to: goal, at: Double(at) / 60, by: 1 / 60, home: home, unit: stage.unit) }
        let startAt = calm.mark.at
        calm.rise(at: 1)
        for at in 61...150 {
            calm.go(to: goal, at: Double(at) / 60, by: 1 / 60, home: home, unit: stage.unit)
            #expect(calm.mark.at == startAt && calm.markBlend == 0, "Reduce Motion keeps the mark stationary while fading out")
        }
        #expect(calm.mark.seen == 0)
    }

    /// When a tour comes next it never gets lighter, and the last picture of the steps is the first one of the tour.
    @Test func intoATourItStaysAsDarkAsItIs() throws {
        let file = try #require(Bundle.xdiveClient.file("show.json", in: "mac-look-app")), show = try JSONDecoder().decode(Show.self, from: Data(contentsOf: file)), tour: TourLook = MacLook.current.rows()
        let stage = ShowStage(size: CGSize(width: 1470, height: 956), pointer: .zero), places = StepsPlaces(stage: stage), film = ShowNow(show, at: show.ends, on: stage, name: "")
        let ready = StepsLight.Goal(SampleFirstMinute.guide(showing: "ready"), after: film, show, places, at: 0) { $0 }
        var light = StepsLight(after: film, isLit: true), picture = film, least = 1.0
        for at in 1...240 { light.go(to: ready, at: Double(at) / 60, by: 1 / 60, home: .zero, unit: stage.unit) }
        light.rise(at: 4, into: tour.dark)
        #expect(light.ends == 4 + StepsLight.toHome, "it is over when the mark is in its icon")
        for at in 241...(240 + Int(StepsLight.toHome * 60) + 1) {
            light.go(to: ready, at: Double(at) / 60, by: 1 / 60, home: .zero, unit: stage.unit)
            light.paint(&picture, at: Double(at) / 60)
            // What the lamp and the softness make dark together.
            let both = 1 - (1 - picture.light.dark) * (1 - light.soft.share * light.shade * light.light.dark)
            least = min(least, both)
        }
        #expect(least > min(ready.light.dark, tour.dark) - 0.01)
        let first = TourLight(tour, isCalm: false, isDark: true).dark(at: 0)
        #expect(light.soft.share > 0.99 && light.soft.lit.isEmpty && first.share > 0.99 && first.lit.isEmpty)
        #expect(light.shade > 0.99 && abs(light.light.dark - tour.dark) < 0.01, "as dark as the tour, and all of it comes with the softness")
        #expect(picture.light.dark < 0.02 && picture.light.beam < 0.02 && picture.light.pool < 0.02 && picture.trio.seen == 0, "nothing of the lamp is left that could go out")
    }

    /// The light rests on what macOS asks, in its shape, and round it the stage is as dark as before all the while.
    @Test func whatMacOSAsksIsInTheLight() throws {
        let file = try #require(Bundle.xdiveClient.file("show.json", in: "mac-look-app")), show = try JSONDecoder().decode(Show.self, from: Data(contentsOf: file))
        let stage = ShowStage(size: CGSize(width: 1470, height: 956), pointer: .zero), places = StepsPlaces(stage: stage), film = ShowNow(show, at: show.ends, on: stage, name: "")
        func goal(_ card: String) -> StepsLight.Goal { StepsLight.Goal(SampleFirstMinute.guide(showing: card), after: film, show, places, at: 0) { $0 } }
        let before = goal("hands"), asks = goal("hands-on"), window = CGRect(x: 500, y: 200, width: 480, height: 400)
        #expect(before.lit.isEmpty && asks.lit == [LitThing(window, corner: LitThing.windowCorner)])
        // Sample `hands-on` places `macSwitch` at (896, 300, 44, 22) -> midpoint (918, 311).
        #expect(abs(asks.light.on.x - 918) < 1 && abs(asks.light.on.y - 311) < 1, "beam aims directly at the switch inside System Settings")
        var light = StepsLight(after: film, isLit: true), at = 0.0, least = 1.0
        func pass(_ goal: StepsLight.Goal, _ frames: Int) -> [Double] {
            (0..<frames).map { _ in
                at += 1 / 60
                light.go(to: goal, at: at, by: 1 / 60, home: .zero, unit: stage.unit)
                var picture = film
                light.paint(&picture, at: at)
                // What both of them make dark together, away from the window.
                return 1 - (1 - picture.light.dark) * (1 - light.soft.share * light.shade * light.light.dark)
            }
        }
        _ = pass(before, 240)
        #expect(light.daylight > 0.98)
        least = pass(asks, 120).min() ?? 0
        #expect(light.daylight < 0.15, "center daylight shaft yields smoothly when LightOn spotlights System Settings")
        #expect(least > min(before.light.dark, asks.light.dark) - 0.02 && light.on.now.lit.map(\.frame.width).allSatisfy { abs($0 - 480) < 1 })
        #expect((pass(before, 120).min() ?? 0) > min(before.light.dark, asks.light.dark) - 0.02)
        #expect(light.soft.share > 0.99 && light.soft.lit.isEmpty && light.shade < 0.01, "under the lamp alone the desktop is only soft")
    }

    /// They allow it: from the window their AI looks at the light opens over the whole desktop, and nothing that was in it gets dark on the way.
    @Test func whenYourAIsMaySeeTheLightComesIn() throws {
        let file = try #require(Bundle.xdiveClient.file("show.json", in: "mac-look-app")), show = try JSONDecoder().decode(Show.self, from: Data(contentsOf: file))
        let all = CGRect(x: 0, y: 0, width: 1470, height: 956), window = CGRect(x: 300, y: 120, width: 500, height: 300), corner = CGPoint(x: 1470, y: -100)
        let stage = ShowStage(size: all.size, pointer: .zero, windows: [window, CGRect(x: 850, y: 90, width: 420, height: 300)]), places = StepsPlaces(stage: stage), film = ShowNow(show, at: show.ends, on: stage, name: "")
        func goal(_ card: String) -> StepsLight.Goal { StepsLight.Goal(SampleFirstMinute.guide(showing: card), after: film, show, places, at: 1) { $0.offsetBy(dx: -corner.x, dy: -corner.y) } }
        let asks = goal("eyes"), yes = goal("eyes-yes"), shared = window.offsetBy(dx: corner.x, dy: corner.y)
        #expect(asks.lit.map(\.frame) == [shared] && yes.lit == [LitThing(all.offsetBy(dx: corner.x, dy: corner.y), corner: 0)])
        var light = StepsLight(after: film, isLit: true), at = 0.0, wide: [Double] = [], darkest = 0.0
        func pass(_ goal: StepsLight.Goal, _ frames: Int) {
            wide = []
            for _ in 0..<frames {
                at += 1 / 60
                light.go(to: goal, at: at, by: 1 / 60, home: .zero, unit: stage.unit)
                var picture = film
                light.paint(&picture, at: at)
                wide.append(Double(light.soft.lit.first?.frame.width ?? 0))
                darkest = max(darkest, picture.light.dark, light.soft.dark(at: CGPoint(x: shared.midX, y: shared.midY), MacLook.current.rows()))
            }
        }
        pass(asks, 240)
        darkest = 0
        pass(yes, 90)
        #expect(darkest < 0.02 && zip(wide, wide.dropFirst()).allSatisfy { $1 > $0 - 0.5 } && abs((wide.last ?? 0) - 1470) < 2, "\(darkest), \(wide.suffix(3))")
        #expect(light.light.beam < 0.02 && light.light.pool < 0.02, "no lamp stands before what they see")
        var calm = StepsLight(after: film, isLit: true, isCalm: true), picture = film
        calm.ring(from: .zero, far: 900, strong: 1, at: 0)
        calm.paint(&picture, at: 0.2)
        #expect(picture.rings.isEmpty, "with Reduce Motion nothing runs over the screen")
    }

    /// While it is said what an AI sees, the light goes from one of their windows to the next and has the shape of each. Of one with another
    /// in front of it, the part that is to be seen is lit.
    @Test func theLightGoesFromWindowToWindow() {
        #expect(StepsPlaces.lookEach >= 2.5, "the eye spotlight dwells long enough to follow calmly")
        let size = CGSize(width: 1470, height: 956), front = CGRect(x: 100, y: 80, width: 500, height: 300), covered = CGRect(x: 300, y: 200, width: 600, height: 300), free = CGRect(x: 950, y: 90, width: 420, height: 800)
        func seen(_ windows: [CGRect]) -> [LitThing] {
            let places = StepsPlaces(stage: ShowStage(size: size, pointer: .zero, windows: windows))
            return (0..<8).map { places.looks(at: Double($0) * StepsPlaces.lookEach + 0.1).thing }
        }
        let all = seen([front, covered, free]), words = StepsPlaces(stage: ShowStage(size: size, pointer: .zero)).words
        #expect(Set(all.map(\.frame.minX)) == [front.minX, front.maxX, free.minX] && all.contains { $0.frame == CGRect(x: 600, y: 200, width: 300, height: 300) })
        #expect(all.allSatisfy { $0.corner == LitThing.windowCorner && $0.frame.maxY < words }, "the words stay on the dark")
        #expect(Set(seen([front, front.insetBy(dx: 40, dy: 40), free]).map(\.frame.minX)) == [front.minX, free.minX], "nothing is to be seen of the one behind")
        let few = seen([front])
        #expect(few.contains { $0.frame == front } && few.filter { $0.frame != front }.allSatisfy { !$0.frame.intersects(front) && $0.corner == $0.frame.width / 2 }, "with few windows it looks at the desktop too")
        #expect(Set(seen([]).map(\.frame.minX)).count == 4)
    }

    /// Any one sign may wake up while its neighbours sleep. Reserve room for both poses at once.
    @Test(arguments: 1...12) func everyAppHasItsPlaceOnTheStage(count: Int) {
        let cursor: CursorLook = MacLook.current.rows()
        let apps = ["Claude Code", "Codex", "GitHub Copilot CLI", "pi", "Antigravity"]
        let names = (0..<count).map { apps[$0 % apps.count] }
        let sizes = [CGSize(width: 1280, height: 800), CGSize(width: 1470, height: 956), CGSize(width: 1728, height: 1117),
                     CGSize(width: 2560, height: 1440), CGSize(width: 1080, height: 1920)]
        for size in sizes {
            let stage = ShowStage(size: size, pointer: .zero), places = StepsPlaces(stage: stage)
            let free = CGRect(x: 0, y: size.height * 0.08, width: size.width, height: places.words - size.height * 0.08)
            let roundTopClear = max(size.height * 0.165, 140 * stage.unit)
            let unit = Double(stage.unit)
            let you = CGRect(x: places.middle.x - 150 * unit, y: places.middle.y - 40 * unit, width: 300 * unit, height: 80 * unit)
            func check(_ tips: [CGPoint], _ big: Double, _ signs: [CGRect], round: Bool) {
                let card = cursor.sized(big).card
                #expect(tips.count == count && signs.count == count)
                var taken: [CGRect] = []
                for (name, pair) in zip(names, zip(tips, signs)) {
                    let wide = ShowPicture.wide(name, cursor, size: big)
                    let out = CGRect(origin: pair.0, size: CGSize(width: wide, height: card.y + card.height))
                    let one = pair.1.union(out)
                    #expect(free.contains(one) && (!round || (!one.intersects(you) && one.minY >= roundTopClear)), "\(count) on \(size): \(one)")
                    for other in taken { #expect(!one.intersects(other), "\(count) on \(size): \(one) and \(other)") }
                    taken.append(one)
                }
            }
            let first = places.apps(names)
            let signs = places.signs(names).map { pose in
                CGRect(x: pose.at.x - pose.side / 2, y: pose.at.y - pose.side / 2, width: pose.side, height: pose.side + 32 * pose.size)
            }
            check(first.tips, first.size, signs, round: false)
            let last = places.round(names)
            let beds = zip(names, last.tips).map { name, tip in
                let pose = places.asleep(name, at: tip, size: last.size)
                let sign = CGRect(x: pose.at.x - pose.side / 2, y: pose.at.y - pose.side / 2, width: pose.side, height: pose.side)
                return places.bed(name, at: tip, size: last.size).union(sign)
            }
            check(last.tips, last.size, beds, round: true)
        }
    }

    /// A sign falls out of the lamp and gives way where it lands, in the moment it is heard. In time its cursor comes out from behind it.
    @Test func aSignLandsWhenItIsHeardAndItsCursorComesOutOfIt() throws {
        let places = StepsPlaces(stage: ShowStage(size: CGSize(width: 1470, height: 956), pointer: .zero)), (tips, size) = places.apps(["Codex"])
        let lamp = SignPose(at: CGPoint(x: 735, y: 48), side: 16, size: 1, seen: 0), sign = places.signs(["Codex"])[0], cursor = SignPose.cursor(at: tips[0], size: size)
        func moves(_ from: SignPose?, _ to: SignPose, isCalm: Bool = false) -> [SignMove] { StepsApps.moves(from: from, to: to, at: 100, place: 2, .apps, lamp: lamp, isCalm: isCalm) }
        func pose(_ moves: [SignMove], _ time: Double) throws -> SignPose { try #require(StepsApps.pose(moves, at: time)) }
        let falls = moves(nil, sign), lands = 100 + StepsApps.starts + 2 * StepsApps.each + SignMove.air, there = try pose(falls, lands + 0.0001)
        #expect(try pose(falls, 100).seen == 0)
        #expect(abs(there.at.x - sign.at.x) < 0.5 && abs(there.at.y - sign.at.y) < 0.5 && there.flat > 1.2 && there.seen == 1)
        #expect(try pose(falls, lands + 1) == sign)
        let comes = moves(sign, cursor), out = try pose(comes, 101)
        #expect(try pose(comes, 100.1).out == 0 && pose(comes, 100.4).out > 0.5)
        #expect(out == cursor && abs(out.tip.x - tips[0].x) < 0.01 && abs(out.tip.y - tips[0].y) < 0.01)
        // One that was in before does both by itself.
        let both = moves(nil, cursor)
        #expect(try pose(both, lands + 0.4).out == 0 && pose(both, lands + 2) == cursor)
        // With Reduce Motion nothing moves: it is there, or it isn't.
        for time in stride(from: 100.0, to: 101, by: 0.1) { #expect(try pose(moves(nil, sign, isCalm: true), time).at == sign.at && pose(moves(sign, cursor, isCalm: true), time) == cursor) }
    }

    @Test func withReduceMotionSignsAppearAndDisappearInPlace() {
        let lamp = SignPose(at: CGPoint(x: 735, y: 48), side: 16, size: 1, seen: 0)
        let sign = SignPose(at: CGPoint(x: 500, y: 300), side: 150, size: 2)
        let cursor = SignPose.cursor(at: CGPoint(x: 300, y: 250), size: 1)
        for (from, to) in [(lamp, sign), (sign, cursor), (cursor, lamp)] {
            let moves = StepsApps.moves(from: from, to: to, at: 0, place: 2, .apps, lamp: lamp, isCalm: true)
            for time in [0.0, 0.1, 0.5, 1.0] { #expect(StepsApps.pose(moves, at: time) == to) }
        }
    }

    @Test func theyLookAtYourPointer() {
        let sign = SignPose(at: CGPoint(x: 500, y: 300), side: 150, size: 2)
        let right = StepsApps.turns(from: sign, to: CGPoint(x: 900, y: 300)).sign, below = StepsApps.turns(from: sign, to: CGPoint(x: 500, y: 700)).sign
        #expect(right.axis.y > 0.99 && right.far > 10 && below.axis.x < -0.99 && below.far > 10)
        #expect(StepsApps.turns(from: sign, to: sign.at).sign.far < 0.1 && StepsApps.turns(from: sign, to: nil).sign.far == 0)
    }

    /// Whoever isn't needed at the end is awake as it comes, and nods off. Touched, it wakes up at once, and its cursor comes out.
    @Test func whoIsNotNeededSleepsUntilItIsTouched() throws {
        let places = StepsPlaces(stage: ShowStage(size: CGSize(width: 1470, height: 956), pointer: .zero)), (tips, size) = places.round(["Juno", "Codex"])
        let lamp = SignPose(at: CGPoint(x: 735, y: 48), side: 16, size: 1, seen: 0), asleep = places.asleep("Codex", at: tips[1], size: size), out = SignPose.cursor(at: tips[1], size: size)
        func moves(_ from: SignPose?, _ to: SignPose, isCalm: Bool = false) -> [SignMove] { StepsApps.moves(from: from, to: to, at: 100, place: 1, .everybody, lamp: lamp, isCalm: isCalm) }
        func pose(_ moves: [SignMove], _ time: Double) throws -> SignPose { try #require(StepsApps.pose(moves, at: time)) }
        let comes = moves(nil, asleep), rests = try stride(from: 100.0, to: 107, by: 0.05).map { try pose(comes, $0).rest }
        #expect(try pose(comes, 101.4).rest == 0 && pose(comes, 101.4).seen == 1 && pose(comes, 101.4).out == 0)
        #expect(zip(rests, rests.dropFirst()).contains { $1 < $0 - 0.01 } && rests.last == 1, "it catches itself once before it sleeps")
        let wakes = moves(asleep, out)
        #expect(try pose(wakes, 100.45).out > 0.5 && pose(wakes, 101) == out)
        let leaves = moves(out, asleep), behind = try pose(leaves, 100.6)
        #expect(behind.out == 0 && behind.rest == 0 && behind.at == asleep.at, "first it goes back behind its sign")
        #expect(try pose(leaves, 107) == asleep)
        #expect(try pose(moves(nil, asleep, isCalm: true), 101) == asleep && pose(moves(asleep, out, isCalm: true), 100) == out, "with Reduce Motion nothing moves")
    }

    private func wakeButton(in guide: FirstMinuteGuide, for app: AIApp) async throws -> [String] {
        let size = try #require(guide.stage?.size)
        let places = StepsPlaces(stage: ShowStage(size: size, pointer: .zero))
        let view = StepsApps(guide: guide, places: places, shows: .everybody, still: 10)
        let window = hidden(view, size: size)
        defer { window.close() }
        var heard: [String] = []
        guide.onSign = { heard.append("\($0) \($1)") }
        try await withAScreenReader {
            try await settle(window)
            let wake = look.sign.wake.replacingOccurrences(of: "{app}", with: app.name)
            #expect(labels(in: window.contentView).filter { $0 == wake }.count == 1)
            try press(wake, in: window.contentView)
            try await settle(window)
        }
        return heard
    }

    @Test func aScreenReaderCanWakeASignWithoutHovering() async throws {
        let app = try #require(world.here.first)
        world.here[0].isIn = true
        let guide = guide(at: .ready, onStage: true)
        let heard = try await wakeButton(in: guide, for: app)
        #expect(heard == ["\(app.id) touched", "\(app.id) pressed"])
    }

    @Test func onlyTheAppTheyMetIsAwakeWhenTwoHaveTheSameName() async throws {
        somebodyComes()
        world.here = ["other", "claude-code"].map { id in
            AIApp(HarnessDefinition(id: id, name: "Claude Code", category: "app"), isIn: true)
        }
        let guide = guide(at: .ready, onStage: true)
        let heard = try await wakeButton(in: guide, for: world.here[0])
        #expect(heard == ["other touched", "other pressed"])
    }

    // MARK: What macOS is asked

    /// macOS takes a moment to come. Until then they see what they said yes to, so nobody wonders whether the press counted.
    @Test(arguments: [FirstMinute.Beat.hands, .eyes]) func whatYouAllowIsSeenAtOnce(at beat: FirstMinute.Beat) {
        let guide = guide(at: beat, onStage: true), shows = guide.card?.shows
        var allowed: [FirstMinute.Beat] = []
        guide.onAllow = { allowed.append($0) }
        #expect(guide.card?.isAllowed == false)
        guide.press()
        #expect(allowed == [beat] && guide.card?.isAllowed == true && guide.card?.shows == shows)
        guide.look(now: look.seconds.stays - 1)
        #expect(guide.card?.isAllowed == true)
        guide.look(now: look.seconds.stays + 1)
        #expect(guide.card?.id == beat.rawValue && guide.card?.isAllowed == false, "nothing came, so it can be pressed again")
        guide.press()
        #expect(allowed == [beat, beat] && guide.card?.isAllowed == true)
        world.macWindows = [CGRect(x: 500, y: 200, width: 480, height: 400)]
        guide.look(now: look.seconds.stays + 2)
        #expect(guide.card == nil, "macOS asks now, and the light is on that")
        world.macWindows = []
        guide.look(now: look.seconds.stays + 3)
        #expect(guide.card?.id == beat.rawValue && guide.card?.isAllowed == false, "they closed it without a yes")
    }

    /// Where macOS has allowed it before, only their yes is missing. No settings open for nothing, and they see all the same what they allowed.
    @Test func whatMacOSAllowsAlreadyIsNotAskedAgain() {
        world.facts = .init(hands: true, eyes: true)
        world.macWindows = [CGRect(x: 500, y: 200, width: 480, height: 400)]
        let guide = guide(at: .eyes, onStage: true)
        var allowed: [FirstMinute.Beat] = []
        guide.onAllow = { allowed.append($0) }
        guide.press()
        #expect(world.did == ["agree"] && allowed == [.eyes] && guide.card?.isAllowed == true)
        guide.look(now: look.seconds.opens - 0.1)
        #expect(guide.card?.id == "eyes" && guide.card?.isAllowed == true)
        guide.look(now: look.seconds.opens + 0.1)
        #expect(guide.minute.beat == .you && guide.card?.id == "you", "and on it goes by itself")
        #expect(!world.did.contains("tidy"), "the Settings window was theirs")
    }

    /// Wherever it is in its round when they allow it: the message is on its way half a second later, and stays.
    @Test func whatItWroteIsSentAtOnce() {
        for from in stride(from: 0.01, to: 5.4, by: 0.1) {  // not where the round closes: the end and the start are one moment
            let since = 5400 + from, sent = StepsHands.moment(at: since + StepsHands.quick + 0.001, since: since)
            #expect(sent >= 3.1 && sent <= 4.4 && abs(StepsHands.moment(at: since, since: since) - from) < 0.001, "\(from): \(sent)")
            #expect(StepsHands.moment(at: since + 3, since: since) == StepsHands.moment(at: since + 30, since: since) && abs(StepsHands.moment(at: since + 3, since: since) - 4.4) < 0.001)
        }
        #expect(abs(StepsHands.moment(at: 5401, since: nil) - 1) < 0.001, "else it goes round")
        #expect(StepsHands.still(nil) == 3 && abs(StepsHands.still(10) - 4.4) < 0.001, "on a picture it is written, and then it is sent")
    }

    @Test func itPointsAtTheSwitchOnlyAfterYouAskedForItAndGoesOnWhenItIsOn() {
        world.macSwitch = CGRect(x: 900, y: 300, width: 38, height: 22)  // that window was open anyway
        let guide = guide(at: .hands)
        #expect(guide.card?.id == "hands" && world.did.isEmpty)
        guide.press()
        SampleFirstMinute.arrive(guide)
        #expect(world.did == ["ask hands"] && guide.card?.id == "hands-on")
        #expect(abs(guide.pointer.glide.current.y - 311) < 1 && guide.pointer.glide.current.x > 938)
        world.facts.hands = true
        guide.look(now: 1)
        SampleFirstMinute.arrive(guide, from: 1)
        #expect(guide.card?.id == "eyes" && world.did.suffix(2) == ["tidy", "remember eyes"], "what macOS put there goes again")
    }

    /// From macOS 27.3 on the page for `hands` has no switch: xdive is added with +. The one for `eyes` still has its switch.
    @Test func itSaysWhatIsReallyThereOnTheNewestMacOS() {
        world.asksWhichApps = true
        world.macSwitch = CGRect(x: 500, y: 200, width: 480, height: 400)
        let guide = guide(at: .hands)
        guide.press()
        SampleFirstMinute.arrive(guide)
        #expect(guide.card?.id == "hands-apps" && guide.card?.words.title.contains("+") == true)
        for button in ["Override System Protections", "Choose Apps"] { #expect(guide.card?.words.text?.contains(button) == true, "macOS's own word for it") }
        world.facts.hands = true
        guide.look(now: 1)
        let now = SampleFirstMinute.arrive(guide, from: 1)
        guide.press()
        SampleFirstMinute.arrive(guide, from: now)
        #expect(guide.card?.id == "eyes-on")
    }

    @Test func youAgreeToTheWordsYouRead() {
        let guide = guide(at: .eyes)
        #expect(guide.card?.words.text == world.sent)
        world.sent = "Somebody else gets it now."
        guide.press()
        #expect(world.did.isEmpty && guide.card?.words.text == "Somebody else gets it now.", "it changed just now: you read it first")
        guide.press()
        #expect(world.did == ["agree", "ask eyes"])
    }

    @Test func laterAgreesToNothing() {
        let guide = guide(at: .eyes)
        guide.goOn()
        #expect(world.did == ["remember you"] && !world.facts.agreed)
    }

    // MARK: Shown round

    /// The tour speaks with the same cursor. Then the first minute has the last word.
    @Test func aTourShowsYouRoundAndThenItIsOver() throws {
        world.facts = .init(agreed: true, hands: true, eyes: true)
        let guide = guide(at: .ready, onStage: true)
        guide.press()
        guide.look(now: 1)
        #expect(world.showsRound == nil, "it waits until the stage is gone")
        let dark = NSScreen.screens.map { DarkScreen($0, nil, level: .normal) }
        guide.dark = dark
        guide.stage = nil
        guide.look(now: 2)
        #expect(world.did.suffix(2) == ["remember round", "show round"])
        #expect(world.dark.count == dark.count && zip(world.dark, dark).allSatisfy { $0.panel === $1.panel } && guide.dark.isEmpty, "the tour goes on in the dark the stage leaves")
        guide.pointer.say(GuideCard(id: "tour", title: "This is where I live."))
        let stood = world.stood
        guide.look(now: 3)
        #expect(world.stood == stood, "the AI the tour is about is held by the tour, and nobody lets go of it")
        #expect(guide.pointer.card?.id == "tour" && world.did.last == "show round", "it doesn't talk in between, and begins once")
        let icon = try #require(world.icon)
        world.popover = CGRect(x: icon.midX - 230, y: 40, width: 460, height: 380)
        #expect(guide.pointer.home.x < icon.midX - 230)
        world.showsRound?()
        SampleFirstMinute.arrive(guide, from: 4)
        #expect(guide.card?.id == "bye" && guide.card?.shows == .nothing && guide.pointer.card?.press == nil)
        #expect(world.popover == nil && guide.pointer.glide.current == guide.pointer.spot(beside: icon).tip, "it says where it lives, so it stands at its icon and nothing hangs there")
    }

    /// The old one is gone when somebody asks for the first minute anew, also between its last step and the tour.
    @Test func whoBeginsAnewIsNotShownRoundByTheOldOne() {
        world.facts = .init(agreed: true, hands: true, eyes: true)
        let guide = guide(at: .ready, onStage: true)
        guide.press()
        guide.drop()
        guide.stage = nil
        #expect(guide.minute.beat == .round && !world.did.contains("show round") && world.stands == nil)
    }

    // MARK: What it says

    /// Every card there are words for comes up, says all of it, and fits its window or its stage. Set XDIVE_CURSOR_PICTURES to a folder
    /// to look at those in the window; `XdiveApp --shot first-minute-all` draws them as a person sees them.
    @Test func everyCardComesUpAndFits() throws {
        let folder = ProcessInfo.processInfo.environment["XDIVE_CURSOR_PICTURES"].map(URL.init(fileURLWithPath:))
        for id in look.cards.keys.sorted() where look.cards[id]?.title != "" {
            for count in id == "hello" ? [1, 3, 11] : [3] {
                let guide = SampleFirstMinute.guide(showing: id, apps: count)
                let card = try #require(guide.card, "\(id)")
                #expect(card.id == id)
                for words in [card.words.title, card.words.text, card.words.press, card.words.later].compactMap({ $0 }) {
                    #expect(!words.isEmpty && !words.contains("{"), "\(id): \(words)")
                }
                if card.isOnStage {
                    // The smallest screen, and for the one with the most on it a usual one, too.
                    for size in [CGSize(width: 1024, height: 768)] + (id == "hello" ? [CGSize(width: 1470, height: 956)] : []) {
                        let guide = SampleFirstMinute.guide(showing: id, apps: count, stage: size), places = StepsPlaces(stage: ShowStage(size: size, pointer: .zero))
                        let picture = try #require(draw(StepsView(guide: guide, places: places, isStill: true), .dark, size))
                        #expect(isFreeAtItsEdges(picture), "\(id) with \(count) apps doesn't fit on \(size)")
                    }
                    continue
                }
                for scheme in [ColorScheme.light, .dark] {
                    let picture = try #require(draw(GuideView(guide: guide.pointer), scheme))
                    #expect(isFreeAtItsEdges(picture), "\(id) with \(count) apps doesn't fit its window")
                    let name = "first-minute-\(id)\(count == 3 ? "" : "-\(count)")-\(scheme == .dark ? "dark" : "light").png"
                    if let folder { try picture.representation(using: .png, properties: [:])?.write(to: folder.appendingPathComponent(name)) }
                }
            }
        }
    }
}

@MainActor func draw(_ view: some View, _ scheme: ColorScheme, _ size: CGSize = GuideView.size) -> NSBitmapImageRep? {
    let host = NSHostingView(rootView: view.environment(\.colorScheme, scheme).environment(\.livingAvatarStatic, true))
    host.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
    host.frame = NSRect(origin: .zero, size: size)
    host.layoutSubtreeIfNeeded()
    guard let picture = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return nil }
    host.cacheDisplay(in: host.bounds, to: picture)
    return picture
}

func isFreeAtItsEdges(_ picture: NSBitmapImageRep) -> Bool {
    let (wide, high) = (picture.pixelsWide, picture.pixelsHigh)
    func isFree(_ x: Int, _ y: Int) -> Bool { (picture.colorAt(x: x, y: y)?.alphaComponent ?? 0) < 0.02 }
    return (0..<wide).allSatisfy { isFree($0, 0) && isFree($0, high - 1) } && (0..<high).allSatisfy { isFree(0, $0) && isFree(wide - 1, $0) }
}
