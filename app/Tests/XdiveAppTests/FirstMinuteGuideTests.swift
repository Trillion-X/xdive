import AppKit
import ScreenLookMacChrome
import SwiftUI
import Testing
@testable import XdiveApp
@testable import XdiveClient
import XdiveCore

/// xdive's own cursor shows you round: it flies out of its icon, stands beside what it means, and goes on when it really happened.
@Suite(.serialized) @MainActor struct FirstMinuteGuideTests {
    private let world = SampleFirstMinute()
    private let look: FirstMinuteLook = MacLook.current.rows()

    /// It stands at this beat, and the clock shows 0.
    private func guide(at beat: FirstMinute.Beat) -> FirstMinuteGuide {
        let guide = FirstMinuteGuide(world: world, saved: beat.rawValue)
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
        #expect(guide.card?.words.title == "Hi Sam, I’m xdive.")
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
        #expect(guide(at: .hello).card?.words.note == "This adds xdive to the tools of these apps. Click one to leave it out. It also brings a voice for your AIs (176 MB).")
        world.voiceToCome = 0
        #expect(guide(at: .hello).card?.words.note == "This adds xdive to the tools of these apps. Click one to leave it out.")
        world.here = []
        #expect(guide(at: .hello).card?.id == "hello-ready" && guide(at: .hello).card?.words.note == nil)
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
        #expect(guide.card?.id == "eyes" && world.did.last == "remember eyes")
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
        #expect(guide.minute.beat == .bye, "nothing to circle and nobody to see without eyes")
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

    /// Every card there are words for comes up, says all of it, and fits its window. Set XDIVE_CURSOR_PICTURES to a folder to look.
    @Test func everyCardComesUpAndFits() throws {
        let folder = ProcessInfo.processInfo.environment["XDIVE_CURSOR_PICTURES"].map(URL.init(fileURLWithPath:))
        for id in look.cards.keys.sorted() {
            for count in id == "hello" ? [1, 3, 40] : [3] {
                let guide = SampleFirstMinute.guide(showing: id, apps: count)
                let card = try #require(guide.card, "\(id)")
                #expect(card.id == id)
                for words in [card.words.title, card.words.text, card.words.note, card.words.press, card.words.later].compactMap({ $0 }) {
                    #expect(!words.isEmpty && !words.contains("{"), "\(id): \(words)")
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

    private func draw(_ view: some View, _ scheme: ColorScheme) -> NSBitmapImageRep? {
        let host = NSHostingView(rootView: view.environment(\.colorScheme, scheme).environment(\.livingAvatarStatic, true))
        host.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        host.frame = NSRect(origin: .zero, size: FirstMinuteView.size)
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
