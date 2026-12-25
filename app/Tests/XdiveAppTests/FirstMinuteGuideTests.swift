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
        if onStage { guide.stage = (CGPoint(x: 735, y: 48), CGPoint(x: 735, y: 382)) }
        guide.begin(now: 0)
        SampleFirstMinute.arrive(guide)
        return guide
    }

    private func somebodyComes(at place: CGRect = CGRect(x: 420, y: 330, width: 190, height: 60)) {
        world.somebody = AIHere(name: "Juno", app: "Claude Code", says: "Hi Sam!", at: place)
        world.facts.somebodyIsHere = true
    }

    private func until(_ isTrue: () -> Bool) async throws {
        for _ in 0..<400 where !isTrue() { try await Task.sleep(for: .milliseconds(5)) }
        try #require(isTrue())
    }

    // MARK: How it comes and goes

    @Test func itFliesOutOfItsIconAndSpeaksWhenItIsThere() throws {
        let guide = FirstMinuteGuide(world: world), icon = try #require(world.icon)
        var moves = 0
        guide.onMove = { moves += 1 }
        guide.begin(now: 0)
        #expect(guide.isHere && moves == 1)
        if !Theme.Motion.reduce {
            #expect(guide.glide.current == CGPoint(x: icon.midX, y: icon.midY))
            #expect(guide.card == nil, "first there, then the words")
        }
        SampleFirstMinute.arrive(guide)
        #expect(guide.card?.id == "hello")
        #expect(guide.card?.words.title == "Look who’s on your Mac." && guide.card?.isOnStage == false)
        #expect(guide.glide.current == guide.glide.target)
        #expect(world.screens[0].contains(guide.glide.current))
        #expect(world.did.isEmpty, "nothing is done before you say so")
    }

    @Test func whenAllIsSaidItGoesHomeIntoItsIcon() throws {
        world.facts = .init(agreed: true, hands: true, eyes: true, ears: true)
        let guide = guide(at: .bye), icon = try #require(world.icon)
        var ended = 0
        guide.onEnd = { ended += 1 }
        #expect(!guide.opensAtLogin, "nothing is switched on for you")
        guide.opensAtLogin = true
        guide.press()
        #expect(guide.card == nil && ended == 0)
        SampleFirstMinute.arrive(guide)
        #expect(ended == 1 && !guide.isHere)
        #expect(guide.glide.current == CGPoint(x: icon.midX, y: icon.midY))
        #expect(world.did == ["open at login", "remember nothing"], "the switch counts now that you pressed the button under it")
        guide.look(now: 99)
        #expect(ended == 1 && guide.card == nil)
    }

    @Test func theLastCardLeavesByItself() {
        world.facts = .init(agreed: true, hands: true, eyes: true, ears: true)
        let guide = guide(at: .bye)
        guide.look(now: look.seconds.asks - 1)
        #expect(guide.card?.id == "bye")
        guide.look(now: look.seconds.asks + 1)
        #expect(guide.minute.beat == nil && world.did == ["remember nothing"], "you pressed nothing, so nothing opens by itself from now on")
    }

    @Test func itStaysWhereYouPutIt() {
        let guide = guide(at: .hello)
        guide.moved(to: CGPoint(x: 300, y: 400))
        guide.look(now: 1)
        #expect(guide.glide.target == CGPoint(x: 300, y: 400) && guide.card?.id == "hello")
        guide.goOn()  // the next card is there too
        SampleFirstMinute.arrive(guide, from: 1)
        #expect(guide.glide.current == CGPoint(x: 300, y: 400) && guide.card?.id == "call")
    }

    @Test func itMakesRoomForYourPopover() {
        let guide = guide(at: .hello), home = guide.glide.current
        world.popover = CGRect(x: 1013, y: 33, width: 364, height: 520)
        guide.look(now: 1)
        SampleFirstMinute.arrive(guide, from: 1)
        #expect(guide.glide.current.x + 300 < 1013 && guide.card?.id == "hello")
        world.popover = nil
        guide.look(now: 3)
        SampleFirstMinute.arrive(guide, from: 3)
        #expect(guide.glide.current == home)
    }

    // MARK: Your AIs

    @Test func yourAppsComeOneByOneAndTheOnesYouLeaveOutDont() async throws {
        let guide = guide(at: .hello), apps = guide.apps
        try #require(apps.count == 3)
        #expect(guide.card?.shows == .apps)
        guide.leave(apps[1])
        guide.press()
        try await until { guide.minute.beat != .hello }
        #expect(world.did == ["voice", "join \(apps[0].id)", "join \(apps[2].id)", "remember call"])
        #expect(guide.joined == [apps[0].id, apps[2].id])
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
            world.chats = (apps, knowMe)
            return guide(at: .call).card?.words.text ?? ""
        }
        #expect(text(["Claude Code"]).hasPrefix("Paste one line into a chat in Claude Code. "))
        #expect(text(["Claude Code", "Codex", "Cursor", "Pi"]).hasPrefix("Paste one line into a chat in Claude Code, Codex or Cursor. "))
        #expect(text([]).hasPrefix("Paste one line into a chat with your AI. "))
        #expect(text(["Claude Desktop"], false).hasPrefix("Quit Claude Desktop and open it again, so it knows me. "))
    }

    @Test func theVoiceIsNamedWhileItIsStillToCome() {
        #expect(guide(at: .hello).card?.words.note == "This adds xdive to the tools of these apps. Click one to leave it out. A voice for your AIs is on its way, too (176 MB).")
        world.voiceToCome = 0
        #expect(guide(at: .hello).card?.words.note == "This adds xdive to the tools of these apps. Click one to leave it out.")
        world.here = world.here.map { var app = $0; app.isIn = true; return app }
        #expect(guide(at: .hello).card?.id == "hello-ready" && guide(at: .hello).card?.words.note == nil)
        world.here = []
        #expect(guide(at: .hello).card?.id == "hello-none")
    }

    @Test func itStandsBesideThemAndGoesAlongWhenTheyMove() {
        somebodyComes()
        let guide = guide(at: .hi), first = guide.glide.current
        #expect(first.x > 610 && abs(first.y - 360) < 1 && !guide.onLeft)
        somebodyComes(at: CGRect(x: 450, y: 330, width: 190, height: 60))
        guide.look(now: 1)
        #expect(guide.card?.id == "hi" && guide.glide.target.x == first.x + 30, "a little: it goes along and keeps talking")
        SampleFirstMinute.arrive(guide, from: 1)
        somebodyComes(at: CGRect(x: 1300, y: 600, width: 150, height: 60))
        guide.look(now: 2)
        if !Theme.Motion.reduce { #expect(guide.card == nil, "far: it flies there first") }
        SampleFirstMinute.arrive(guide, from: 2)
        #expect(guide.card?.id == "hi" && guide.onLeft, "at the edge its card hangs to the left")
        #expect(world.screens[0].contains(guide.glide.current))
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
        guide.said(to: "Juno")
        world.isWriting = false
        guide.look(now: 60)
        #expect(guide.card?.words.title == "Juno got your message.")
        guide.look(now: 59 + look.seconds.asks)
        #expect(guide.minute.beat == .hi, "an answer may still come")
        guide.look(now: 61 + look.seconds.asks)
        #expect(guide.minute.beat == .hands)
    }

    @Test func itIsQuietUntilYouHadTimeToReadTheirAnswer() {
        somebodyComes()
        let guide = guide(at: .hi)
        guide.said(to: "Juno")
        guide.look(now: 5)
        #expect(guide.minute.beat == .hi, "what stood there before is no answer")
        world.somebody?.says = "Nice to meet you."
        guide.look(now: 6)
        world.somebody?.says = nil
        guide.look(now: 5 + look.seconds.reads)
        #expect(guide.minute.beat == .hi && guide.card?.id == "hi-done")
        guide.look(now: 6 + look.seconds.reads)
        #expect(guide.minute.beat == .hands)
    }

    @Test func youNeedNotWaitForTheAnswer() {
        somebodyComes()
        let guide = guide(at: .hi)
        guide.said(to: "Juno")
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
        somebodyComes()
        guide.look(now: 1)
        SampleFirstMinute.arrive(guide, from: 1)
        #expect(guide.minute.beat == .hi && world.did == ["call \(first.id)", "remember hi"])
    }

    @Test func whoCouldNotComeSaysWhyAndTheNextOneIsCalled() async throws {
        world.starts = world.here.prefix(2).map(\.id)
        world.calls = { "\($0.name) is not signed in." }
        let able = world.callable(look.call.apps), guide = guide(at: .call)
        try #require(able.count == 2)
        try await until { guide.card?.id == "call-next" }
        #expect(guide.card?.words.text == "\(able[0].name) is not signed in." && guide.card?.words.press == "Call \(able[1].name)")
        guide.press()
        #expect(guide.card?.id == "call-comes")
        try await until { guide.card?.id == "call-failed" }
        #expect(guide.card?.words.title == "\(able[1].name) couldn’t come.")
        world.calls = { _ in nil }
        guide.press()  // it is signed in now
        try await until { world.did == ["call \(able[0].id)", "call \(able[1].id)", "call \(able[0].id)"] }
        #expect(guide.card?.id == "call-comes")
        // It said it was done, and nobody is to be seen.
        guide.look(now: 1)
        guide.look(now: 2 + look.seconds.stays)
        #expect(guide.card?.words.text == "It started, but it didn’t show up here.")
    }

    // MARK: On the stage

    @Test func onTheStageTheWordsStandThereAndItsCursorStaysInTheLamp() {
        let guide = guide(at: .hands, onStage: true)
        #expect(guide.card?.isOnStage == true && guide.card?.shows == .hands && !guide.isHere)
        guide.press()
        world.macWindows = [CGRect(x: 500, y: 200, width: 300, height: 180)]  // macOS asks first
        guide.look(now: 1)
        #expect(guide.card == nil && guide.macWindows.count == 1, "the light is around what macOS asks, and nothing else is said")
        (world.macSwitch, world.macWindows) = (CGRect(x: 900, y: 300, width: 38, height: 22), [CGRect(x: 500, y: 200, width: 480, height: 400)])
        guide.look(now: 2)
        SampleFirstMinute.arrive(guide, from: 2)
        #expect(guide.card?.id == "hands-on" && guide.card?.isOnStage == false && guide.isHere && guide.glide.current.x > 938)
        world.facts.hands = true
        (world.macSwitch, world.macWindows) = (nil, [])
        guide.look(now: 3)
        #expect(guide.card?.id == "eyes" && guide.card?.isOnStage == true && !guide.isHere)
    }

    @Test func whoeverIsHereComesIntoTheLight() {
        somebodyComes()
        let guide = guide(at: .hi, onStage: true)
        #expect(world.did.contains("lead") && guide.somebody == world.somebody?.at)
        world.forget()
        world.isWriting = true
        guide.look(now: 1)
        #expect(!world.did.contains("lead"), "nobody walks away while you write to them")
    }

    @Test func youHearYourselfBeforeItGoesOn() {
        let guide = guide(at: .ears, onStage: true)
        guide.press()
        world.facts.ears = true
        guide.look(now: 1)
        #expect(world.did == ["ask ears", "listen"] && guide.card?.id == "ears-done" && guide.card?.shows == .wave)
        world.hears?([0.8, 0.6])
        #expect(guide.bands == [0.8, 0.6])
        guide.look(now: 2)
        #expect(guide.minute.beat == .ears)
        guide.look(now: 3 + look.seconds.asks)
        #expect(guide.minute.beat == .you && world.did.suffix(3) == ["stop listening", "tidy", "remember you"] && guide.bands.isEmpty, "somebody who says nothing isn't waited for forever")
    }

    @Test func youHearAVoiceInTheirOwnWordsAndTheOneYouTakeStays() async throws {
        (world.facts, world.voiceToCome) = (.init(agreed: true, hands: true, eyes: true, ears: true, hasVoices: true), 0)
        somebodyComes()
        let guide = guide(at: .voice, onStage: true)
        #expect(guide.card?.words.title == "How should Juno sound?" && guide.card?.shows == .voices)
        guide.hear(voice: look.voices[2].id)
        try await until { guide.speaks == nil }
        #expect(world.did.contains("say Hi Sam. How do I sound? in \(look.voices[2].id)") && guide.voice == look.voices[2].id)
        guide.press()
        #expect(world.did.contains("keep \(look.voices[2].id)") && guide.minute.beat == .you)
    }

    @Test func theyCallYouWhatYouWrote() {
        let guide = guide(at: .you, onStage: true)
        #expect(guide.name == "Sam" && guide.card?.shows == .name)
        guide.name = "  Sammy "
        guide.press()
        #expect(world.did.first == "called Sammy" && guide.card?.words.title == "The stage is yours, Sammy.")
    }

    @Test func theLightsGoUpAndThenItStandsAtItsIcon() throws {
        world.facts = .init(agreed: true, hands: true, eyes: true, ears: true)
        let guide = guide(at: .ready, onStage: true)
        var day = 0
        guide.onReady = { day += 1 }
        guide.press()
        #expect(day == 1 && guide.minute.beat == .circle && !guide.isHere, "while it gets light nobody speaks")
        guide.stage = nil
        SampleFirstMinute.arrive(guide, from: 1)
        #expect(guide.card?.id == "circle" && guide.isHere)
    }

    @Test(arguments: [FirstMinute.Beat.hello, .hands, .ears]) func whoHasEnoughHasTheirDesktopBackAtOnce(at beat: FirstMinute.Beat) {
        let guide = guide(at: beat, onStage: true)
        var day = 0
        guide.onReady = { day += 1 }
        if beat == .ears {
            guide.press()
            world.facts.ears = true
            guide.look(now: 1)
        }
        guide.leave()
        #expect(day == 1 && guide.minute.beat == .bye && guide.card == nil && !guide.isHere)
        #expect(beat != .ears || world.did.contains("stop listening"), "the microphone closes")
        guide.stage = nil
        SampleFirstMinute.arrive(guide, from: 1)
        #expect(guide.card?.id == "bye" && guide.isHere)
    }

    @Test func theLightGoesWhereTheTalkIsAndAtTheEndItIsDay() throws {
        let file = try #require(Bundle.xdiveClient.file("show.json", in: "mac-look-app")), show = try JSONDecoder().decode(Show.self, from: Data(contentsOf: file))
        let stage = ShowStage(size: CGSize(width: 1470, height: 956), pointer: .zero), places = StepsPlaces(stage: stage), film = ShowNow(show, at: show.ends, on: stage, name: ""), home = CGPoint(x: 1200, y: 14)
        somebodyComes()
        let guide = guide(at: .hi, onStage: true), goal = StepsLight.Goal(guide, after: film, show, places, at: nil) { $0 }
        #expect(goal.light.on == CGPoint(x: 515, y: 360) && goal.opens.isEmpty)
        var light = StepsLight(after: film, isLit: false)
        #expect(light.light.dark == 0 && light.mark.seen == 0)
        for at in 1...240 { light.go(to: goal, at: Double(at) / 60, by: 1 / 60, home: home, unit: stage.unit) }
        #expect(abs(light.light.dark - goal.light.dark) < 0.01 && hypot(light.light.on.x - 515, light.light.on.y - 360) < 1 && light.mark.seen > 0.99)
        light.rise(at: 4)
        for at in 241...(240 + Int(StepsLight.day * 60) + 1) { light.go(to: goal, at: Double(at) / 60, by: 1 / 60, home: home, unit: stage.unit) }
        #expect(light.light.dark < 0.01 && light.mark.seen == 0 && hypot(light.mark.at.x - home.x, light.mark.at.y - home.y) < 1, "the mark is in its icon, and the desktop is as it was")
    }

    @Test(arguments: [1, 2, 3, 5, 7, 11]) func everyAppHasItsPlaceOnTheStage(count: Int) {
        let cursor: CursorLook = MacLook.current.rows(), names = (0..<count).map { ["Claude Code", "Codex", "GitHub Copilot CLI", "pi", "Antigravity"][$0 % 5] }
        for size in [CGSize(width: 1470, height: 956), CGSize(width: 1280, height: 800), CGSize(width: 2560, height: 1440), CGSize(width: 1080, height: 1920)] {
            let places = StepsPlaces(stage: ShowStage(size: size, pointer: .zero)), (tips, big) = places.apps(names), look = cursor.sized(big)
            let all = zip(tips, names).map { CGRect(origin: $0, size: CGSize(width: ShowPicture.wide($1, cursor, size: big), height: look.card.y + look.card.height)) }
            for (at, one) in all.enumerated() {
                #expect(CGRect(x: 0, y: size.height * 0.08, width: size.width, height: places.words - size.height * 0.08).contains(one), "\(count) on \(size): \(one)")
                for other in all.dropFirst(at + 1) { #expect(!one.intersects(other), "\(count) on \(size): \(one) and \(other)") }
            }
        }
    }

    // MARK: What macOS is asked

    @Test func itPointsAtTheSwitchOnlyAfterYouAskedForItAndGoesOnWhenItIsOn() {
        world.macSwitch = CGRect(x: 900, y: 300, width: 38, height: 22)  // that window was open anyway
        let guide = guide(at: .hands)
        #expect(guide.card?.id == "hands" && world.did.isEmpty)
        guide.press()
        SampleFirstMinute.arrive(guide)
        #expect(world.did == ["ask hands"] && guide.card?.id == "hands-on")
        #expect(abs(guide.glide.current.y - 311) < 1 && guide.glide.current.x > 938)
        world.facts.hands = true
        guide.look(now: 1)
        SampleFirstMinute.arrive(guide, from: 1)
        #expect(guide.card?.id == "eyes" && world.did.suffix(2) == ["tidy", "remember eyes"], "what macOS put there goes again")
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
        #expect(world.did == ["remember ears"] && !world.facts.agreed)
        guide.goOn()
        #expect(guide.minute.beat == .you)
    }

    // MARK: What you do with it

    @Test func youCircleSomethingAndStepBackAndThenItIsOver() {
        world.facts = .init(agreed: true, hands: true, eyes: true, ears: true)
        let guide = guide(at: .circle)
        #expect(guide.card?.shows == .keys(world.keysToTalk) && guide.card?.words.text?.contains("and say what") == true)
        guide.look(now: 1)
        #expect(guide.minute.beat == .circle)
        world.hasCircled = true
        guide.look(now: 2)
        #expect(guide.card?.id == "circle-done" && guide.card?.shows == .nothing)
        world.hasCircled = false  // it was answered, and the ring went
        guide.look(now: 5)
        SampleFirstMinute.arrive(guide, from: 5)
        #expect(guide.card?.id == "room" && guide.card?.shows == .keys(world.keysToTheRoom))
        world.isInRoom = true
        guide.look(now: 6)
        #expect(guide.card == nil, "it doesn't stand in the room's way")
        world.isInRoom = false
        guide.look(now: 7)
        SampleFirstMinute.arrive(guide, from: 7)
        #expect(guide.card?.id == "bye" && guide.card?.shows == .login)
    }

    @Test func aCircleNobodyAsksAboutIsNotWaitedForForever() {
        world.facts = .init(agreed: true, hands: true, eyes: true, ears: true)
        world.hasCircled = true
        let guide = guide(at: .circle)
        guide.look(now: look.seconds.asks - 1)
        #expect(guide.minute.beat == .circle)
        guide.look(now: look.seconds.asks + 1)
        #expect(guide.minute.beat == .room)
    }

    @Test func theKeysLightUpUnderYourFingers() {
        let guide = guide(at: .hello)
        guide.keysAre([.control, .option])
        #expect(guide.held == Set(world.keysToTalk))
        guide.keysAre([])
        #expect(guide.held.isEmpty)
    }

    // MARK: What it says

    /// Every card there are words for comes up, says all of it, and fits its window or its stage. Set XDIVE_CURSOR_PICTURES to a folder
    /// to look at those in the window; `XdiveApp --shot first-minute-all` draws them as a person sees them.
    @Test func everyCardComesUpAndFits() throws {
        let folder = ProcessInfo.processInfo.environment["XDIVE_CURSOR_PICTURES"].map(URL.init(fileURLWithPath:))
        for id in look.cards.keys.sorted() where id != "call-quiet" {
            for count in id == "hello" ? [1, 3, 11] : [3] {
                let guide = SampleFirstMinute.guide(showing: id, apps: count)
                let card = try #require(guide.card, "\(id)")
                #expect(card.id == id)
                for words in [card.words.title, card.words.text, card.words.note, card.words.press, card.words.later].compactMap({ $0 }) {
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
                    let picture = try #require(draw(FirstMinuteView(guide: guide), scheme))
                    #expect(isFreeAtItsEdges(picture), "\(id) with \(count) apps doesn't fit its window")
                    let name = "first-minute-\(id)\(count == 3 ? "" : "-\(count)")-\(scheme == .dark ? "dark" : "light").png"
                    if let folder { try picture.representation(using: .png, properties: [:])?.write(to: folder.appendingPathComponent(name)) }
                }
            }
        }
    }

    private func draw(_ view: some View, _ scheme: ColorScheme, _ size: CGSize = FirstMinuteView.size) -> NSBitmapImageRep? {
        let host = NSHostingView(rootView: view.environment(\.colorScheme, scheme).environment(\.livingAvatarStatic, true))
        host.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        host.frame = NSRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        guard let picture = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return nil }
        host.cacheDisplay(in: host.bounds, to: picture)
        return picture
    }

    private func isFreeAtItsEdges(_ picture: NSBitmapImageRep) -> Bool {
        let (wide, high) = (picture.pixelsWide, picture.pixelsHigh)
        func isFree(_ x: Int, _ y: Int) -> Bool { (picture.colorAt(x: x, y: y)?.alphaComponent ?? 0) < 0.02 }
        return (0..<wide).allSatisfy { isFree($0, 0) && isFree($0, high - 1) } && (0..<high).allSatisfy { isFree(0, $0) && isFree(wide - 1, $0) }
    }
}
