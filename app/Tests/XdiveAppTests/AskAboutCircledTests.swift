import AppKit
import Foundation
import Testing
@testable import XdiveApp
@testable import XdiveClient
@testable import XdiveCore

/// Hold the talk key, circle something, say or write what you want to know: it goes to one AI, together with what you circled.
@MainActor @Suite(.serialized) struct AskAboutCircledTests {
    private final class StillMic: MicrophoneStreaming {
        var onChunk: ((Data) -> Void)?
        var onLevel: ((Double) -> Void)?
        var deviceID: UInt32?
        /// macOS hasn't asked yet whether it may open.
        var isUnasked = false
        private(set) var asked = 0
        func start() throws {}
        func stop() {}
        func ask() { asked += 1 }
    }

    /// xdive with two AIs, and a button called Send where your hand goes.
    private final class Desk {
        let state: AppState
        /// What went to the service over the voice connection, and what an AI got.
        var sent: [Envelope] = []
        var told: [(actor: String, text: String)] = []
        var ways: [String] = []
        var now = 10.0
        private let store: UserDefaults
        private let suite = "ai.xdive.test.ask-about-circled.\(UUID().uuidString)"

        @MainActor init(_ mode: TalkMode, microphone: InputReadiness.Microphone = .allowed) {
            _ = NSApplication.shared
            store = UserDefaults(suiteName: suite)!
            state = AppState(store: store, mic: StillMic())
            state.keyIsSaved = { _ in true }
            state.consent = Disclosure.Consent(accepted: Set(state.recipients))
            state.startAudioWatch = { _ in {} }
            state.decisionsTransport = { _ in throw URLError(.cannotConnectToHost) }  // the xdive that runs on this Mac isn't asked who is here
            state.readPermissions = { .init(screenRecording: true, accessibility: true, microphone: microphone) }
            state.recordReadiness = { _ in }
            state.talkModes = [mode]
            let session = ClientSession(config: SessionConfig())
            state.session = session
            state.wire(session)
            session.connection.sentTap = { [weak self] in self?.sent.append($0) }
            state.controlSocketSend = { [weak self] _, payload, _ in
                if payload["op"] as? String == "actor_steer" {
                    self?.told.append((payload["actor_id"] as? String ?? "", payload["text"] as? String ?? ""))
                    self?.ways.append(payload["modality"] as? String ?? "")
                }
                return ["ok": true]
            }
            session.events.connected(SessionCreated(session: UUID().uuidString))
            session.handle(Envelope(type: EventType.micState, ts: 0, data: ["state": .string("open"), "how": .string("session.create")]))
            state.actors = ["Juno", "Kai"].map {
                ActorSeen(id: "present:\($0)", name: $0, voice: nil, working_on: nil, speaking: false, provider: "claude", on_call: true, lifecycle: "active")
            }
            state.overlay.opensWindows = false
            state.overlay.hand.look = { _, _, tell in await tell(HandThing(rect: CGRect(x: 500, y: 300, width: 90, height: 32), names: ["Send"], kind: "button", app: "Mail"), nil) }
            sent = []
        }
        deinit { store.removePersistentDomain(forName: suite) }

        /// Round the button, and then the hand stands.
        @MainActor func circle() {
            for look in 0 ... 60 {
                now += 1.0 / 60
                let angle = Double(min(look, 48)) / 48 * 2.2 * .pi
                state.overlay.hand.step(pointer: CGPoint(x: 545 + 60 * cos(angle), y: 316 + 32 * sin(angle)), pressed: false, isOpen: false, now: now)
            }
        }
        /// The service heard this.
        @MainActor func hears(_ words: String) {
            _ = state.handleRawSessionEnvelope(Envelope(type: "dictation.final", ts: 0, data: ["text": .string(words)]))
        }
        /// Until it has gone where it goes.
        @MainActor func settles(_ isDone: () -> Bool) async {
            for _ in 0 ..< 6000 where !isDone() { try? await Task.sleep(for: .milliseconds(5)) }
        }
        @MainActor func modes(_ type: String) -> [String] { sent.filter { $0.type == type }.compactMap { $0.data["mode"]?.string } }
        @MainActor var card: ActorHoverGlanceState { state.overlay.actorHoverGlance.state }
    }

    private static let hold = TalkMode(id: "hold", name: "Hold to talk", starts: [.keyDown], stops: [.keyUp])
    private static let always = TalkMode(id: "always", name: "Always listening", starts: [.connected, .keyDown, .woke], stops: [.keyDown], end_on_silence_ms: 800, keeps_listening: true, default: true)

    @Test(arguments: [hold, always]) func whatYouSayGoesWithWhatYouCircled(_ mode: TalkMode) async {
        let desk = Desk(mode), wasListening = desk.state.listening
        #expect(wasListening == (mode.id == "always"))
        desk.state.talk(.keyDown)
        #expect(desk.state.listening, "also while you draw")
        desk.circle()
        #expect(desk.state.listening && desk.modes("audio.mode.set").last == "turn_dictate", "you are heard until you let go, however long you think")
        desk.state.showWhoHears()
        #expect(desk.state.overlay.model.hears?.isOpen == true, "and the screen says so, the panel is closed")
        desk.state.talk(.keyUp)
        #expect(desk.modes(EventType.inputAudioEnd).last == "turn_dictate" && desk.told.isEmpty)
        #expect(desk.state.listening == wasListening, "asking changes nothing about always listening")
        desk.hears("Kai, what does this do?")
        await desk.settles { !desk.told.isEmpty }
        #expect(desk.told.map(\.actor) == ["present:Kai"], "the one you named")
        #expect(desk.told.first?.text.hasPrefix("Kai, what does this do?") == true && desk.told.first?.text.contains("“Send” (button) in Mail") == true)
        // From now on she is the one you talk to.
        desk.state.talk(.keyDown)
        desk.circle()
        desk.state.talk(.keyUp)
        desk.hears("And this?")
        await desk.settles { desk.told.count == 2 }
        #expect(desk.told.map(\.actor) == ["present:Kai", "present:Kai"])
        #expect(!desk.card.isPresented, "nothing had to be typed")
        #expect(desk.ways == ["voice", "voice"], "said out loud, so it's answered out loud")
    }

    /// Whoever you wrote to before: in the middle of a talk you mean the one you talk with.
    @Test func inATalkItGoesToTheOneYouTalkWith() async throws {
        let desk = Desk(Self.always), (juno, kai) = (desk.state.actors[0], desk.state.actors[1])
        #expect(await desk.state.steerActor(kai, text: "Hello") && desk.ways == ["text"])
        desk.state.aiList.hears([try #require(AIList.keyed([juno]).first).key])
        desk.state.talk(.keyDown)
        desk.circle()
        desk.state.talk(.keyUp)
        desk.hears("Make this bigger.")
        await desk.settles { desk.told.count == 2 }
        #expect(desk.told.last?.actor == juno.id && desk.ways.last == "voice")
    }

    /// You are quicker than their answer: it ends only the question it belongs to.
    @Test func aLateAnswerEndsNoLaterQuestion() async {
        let desk = Desk(Self.hold), send = desk.state.controlSocketSend
        var isLate = true
        desk.state.controlSocketSend = { [weak desk] path, payload, seconds in
            let answer = try await send(path, payload, seconds)
            while isLate, desk?.told.count == 1 { try await Task.sleep(for: .milliseconds(5)) }
            return answer
        }
        func circle() {
            desk.state.talk(.keyDown)
            desk.circle()
            desk.state.talk(.keyUp)
        }
        circle()
        desk.hears("Kai, what does this do?")
        await desk.settles { !desk.told.isEmpty }
        circle()
        isLate = false
        try? await Task.sleep(for: .milliseconds(50))
        desk.now += 1
        desk.state.overlay.hand.step(pointer: .zero, pressed: false, isOpen: false, now: desk.now)
        desk.hears("And this?")
        await desk.settles { desk.told.count == 2 }
        #expect(desk.told.map(\.actor) == ["present:Kai", "present:Kai"] && desk.told.last?.text.contains("“Send” (button) in Mail") == true)
    }

    /// The bar says that xDive hears you. Its button takes the question back, and leaves everything else as it was.
    @Test(arguments: [hold, always]) func closingTheMicrophoneTakesTheQuestionBack(_ mode: TalkMode) {
        let desk = Desk(mode), wasListening = desk.state.listening
        desk.state.talk(.keyDown)
        desk.circle()
        desk.state.overlay.model.onHangUp?()
        #expect(!desk.state.overlay.hand.isHeld && desk.state.voiceCaptureMode != .turnDictate)
        #expect(desk.state.listening == wasListening && desk.sent.contains { $0.type == "input.audio.cancel" })
        #expect(desk.modes(EventType.inputAudioEnd).isEmpty, "nothing of it is written down")
    }

    @Test func somebodyYouNeverWroteToIsOnlyProposed() async throws {
        let desk = Desk(Self.hold)
        desk.state.talk(.keyDown)
        desk.circle()
        desk.state.talk(.keyUp)
        await desk.settles { desk.state.overlay.hand.rings.first?.thing.name == "Send" }
        desk.hears("What does this do?")
        #expect(desk.told.isEmpty && desk.card.isPresented && desk.card.messageExpanded)
        let juno = try #require(desk.card.actor)
        #expect(ActorHoverGlanceCard.drafts[juno.id] == "What does this do?" && desk.card.about == "“Send”")
        // Return in the card sends it, with what you circled.
        #expect(await desk.state.overlay.actorHoverGlance.onSendMessage?(juno, "What does this do?") == true)
        #expect(desk.told.first?.text.contains("“Send” (button) in Mail") == true)
        ActorHoverGlanceCard.drafts[juno.id] = nil
        desk.state.overlay.dismissActorHoverGlance()
    }

    @Test func withoutAWordOrAMicrophoneYouTypeIt() {
        for microphone in [InputReadiness.Microphone.allowed, .denied] {
            let desk = Desk(Self.hold, microphone: microphone)
            desk.state.talk(.keyDown)
            desk.circle()
            desk.state.talk(.keyUp)
            desk.hears("")
            #expect(desk.card.isPresented && desk.card.messageExpanded && !desk.state.listening, "\(microphone)")
            desk.state.overlay.dismissActorHoverGlance()
        }
    }

    /// The first minute doesn't ask for the microphone. macOS does, when you hold the keys for the first time, and to answer you let go.
    @Test func theFirstHoldAsksWhetherYouMayBeHeard() throws {
        let desk = Desk(Self.hold), mic = try #require(desk.state.mic as? StillMic)
        mic.isUnasked = true
        desk.state.talk(.keyDown)
        #expect(mic.asked == 1 && !desk.state.listening && desk.modes("audio.mode.set").isEmpty, "nothing opens before you said yes")
        desk.circle()
        #expect(!desk.state.listening, "not for a question about something either")
        desk.state.talk(.keyUp)
        #expect(desk.card.isPresented, "that one you type")
        desk.state.overlay.dismissActorHoverGlance()
        mic.isUnasked = false
        desk.state.talk(.keyDown)
        #expect(mic.asked == 1 && desk.state.listening, "you said yes, and from now on you are heard")
    }

    @Test(arguments: [hold, always]) func whatIsStillCircledIsWhatYouTalkAboutNext(_ mode: TalkMode) async {
        let desk = Desk(mode), wasListening = desk.state.listening
        desk.state.talk(.keyDown)
        desk.circle()
        desk.state.talk(.keyUp)
        desk.hears("")
        #expect(desk.card.isPresented, "you may write it")
        ActorHoverGlanceController().dismissImmediately()  // a card somewhere else closes, and this one still knows why it's open
        desk.state.talk(.keyDown)
        #expect(desk.state.listening && desk.modes("audio.mode.set").last == "turn_dictate", "or say it")
        desk.state.talk(.keyUp)
        #expect(desk.state.listening == wasListening, "the microphone is as it was before")
        desk.hears("Kai, what is it?")
        await desk.settles { !desk.card.isPresented }
        #expect(desk.told.map(\.actor) == ["present:Kai"] && desk.told.first?.text.contains("“Send” (button) in Mail") == true)
        #expect(!desk.card.isPresented, "nobody waits for you to write any more")
    }

    @Test func anotherKeyTakesItBack() {
        let desk = Desk(Self.always)
        desk.state.talk(.keyDown)
        desk.circle()
        desk.state.cancelListening()  // the keys were a shortcut of another program
        #expect(desk.sent.contains { $0.type == "input.audio.cancel" } && !desk.sent.contains { $0.type == EventType.inputAudioEnd && $0.data["mode"]?.string == "turn_dictate" })
        #expect(desk.state.listening && desk.state.voiceCaptureMode == .idle && desk.state.overlay.hand.rings.isEmpty)
        desk.state.talk(.keyUp)
        #expect(desk.told.isEmpty && !desk.card.isPresented)
    }

    @Test func alwaysListeningIsSwitchedOffWhenYouLetGo() {
        let desk = Desk(Self.always)
        desk.state.talk(.keyDown)
        #expect(desk.state.listening, "you may still circle something")
        desk.state.cancelListening()
        #expect(desk.state.listening, "a shortcut of another program changes nothing")
        desk.state.talk(.keyDown)
        desk.state.talk(.keyUp)
        #expect(!desk.state.listening && desk.state.listeningOff)
        desk.state.talk(.keyDown)
        #expect(desk.state.listening, "and on again at once")
        desk.state.talk(.keyUp)
        #expect(desk.state.listening && !desk.card.isPresented)
    }

    @Test func aKeyThatCirclesNothingWorksAsAlways() {
        let desk = Desk(Self.hold)
        desk.state.talk(.keyDown)
        #expect(desk.state.listening)
        desk.state.talk(.keyUp)
        #expect(!desk.state.listening && desk.sent.contains { $0.type == EventType.inputAudioEnd } && desk.modes("audio.mode.set") == ["live"])
        #expect(!desk.card.isPresented)
    }

    private static let drawing = Drawing(id: "drawing:12345678", place: CGRect(x: 50, y: 70, width: 400, height: 300),
                                         isOnPaper: true, picture: Data([0x89, 0x50]), words: [])

    @Test func theLastOneYouWroteToGetsYourDrawingWithYourWords() async throws {
        let desk = Desk(Self.hold), hand = desk.state.overlay.hand
        let actor = try #require(desk.state.actors.last)
        #expect(await desk.state.steerActor(actor, text: "Hello"))
        desk.told = []
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        desk.state.droppedPhotosFolder = folder
        defer { try? FileManager.default.removeItem(at: folder) }
        var gave: [String] = []
        hand.gave = { gave.append($0 + ":" + $1) }
        hand.layer = ({ true }, { await Task.yield(); return Self.drawing })
        desk.state.talk(.keyDown)
        #expect(desk.modes("audio.mode.set").last == "turn_dictate")
        desk.state.talk(.keyUp)
        desk.hears("Please")
        for _ in 0..<300 where gave.isEmpty { try? await Task.sleep(for: .milliseconds(5)) }
        #expect(desk.told.map(\.actor) == [actor.id])
        #expect(desk.told.first?.text.hasPrefix("Please\n\n[They drew") == true && desk.told.first?.text.contains(".png\"") == true)
        #expect(gave == [Self.drawing.id + ":" + actor.id])
        desk.state.controlSocketSend = { _, _, _ in ["ok": false] }
        #expect(await desk.state.overlay.actorHoverGlance.onSendMessage?(actor, "Again") == false)
        #expect(gave.count == 1)
    }

    @Test func theBeginningIsNeverADraft() async throws {
        let desk = Desk(Self.hold), overlay = desk.state.overlay
        overlay.hand.layer = ({ true }, { Self.drawing })
        desk.state.talk(.keyDown)
        desk.state.talk(.keyUp)
        desk.hears("")
        for _ in 0..<300 where !desk.card.isPresented { try? await Task.sleep(for: .milliseconds(5)) }
        defer { overlay.dismissActorHoverGlance() }
        let actor = try #require(desk.card.actor)
        #expect(desk.card.beginning == "Look at what I drew on screen." && desk.card.about == "your drawing")
        overlay.dismissActorHoverGlance()
        #expect(desk.card.beginning == nil && ActorHoverGlanceCard.drafts[actor.id] == nil)
    }

    @Test func whatNobodyGotStandsBesideWhatYouBeganToWrite() async throws {
        let desk = Desk(Self.hold)
        let actor = try #require(desk.state.actors.last)
        #expect(await desk.state.steerActor(actor, text: "Hello"))
        desk.state.controlSocketSend = { _, _, _ in ["ok": false] }
        ActorHoverGlanceCard.drafts[actor.id] = "And then"
        defer {
            ActorHoverGlanceCard.drafts[actor.id] = nil
            desk.state.overlay.dismissActorHoverGlance()
        }
        desk.state.talk(.keyDown)
        desk.circle()
        desk.state.talk(.keyUp)
        desk.hears("In green")
        await desk.settles { desk.card.isPresented }
        #expect(ActorHoverGlanceCard.drafts[actor.id] == "In green\nAnd then")
    }

    @Test func theButtonAndYourWordsEachTakeTheirOwnDrawing() async throws {
        let desk = Desk(Self.hold), overlay = desk.state.overlay
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        desk.state.droppedPhotosFolder = folder
        defer { try? FileManager.default.removeItem(at: folder) }
        let actor = try #require(desk.state.actors.last)
        #expect(await desk.state.steerActor(actor, text: "Hello"))
        desk.told = []
        var isHere = false
        overlay.hand.layer = ({ true }, { while !isHere { try? await Task.sleep(for: .milliseconds(5)) }; return Self.drawing })
        desk.state.talk(.keyDown)
        desk.state.talk(.keyUp)
        desk.hears("In green")
        var next = Self.drawing
        next.id = "drawing:next0000"
        let give = try #require(overlay.screenLayer.onGive)
        give(next)
        await desk.settles { desk.told.count == 1 }
        #expect(desk.told.last?.text.hasPrefix("Look at what I drew on screen.") == true && desk.told.last?.text.contains("Its name is \(next.id).") == true)
        isHere = true
        await desk.settles { desk.told.count == 2 }
        #expect(desk.told.last?.text.hasPrefix("In green") == true && desk.told.last?.text.contains("Its name is \(Self.drawing.id).") == true)
    }

    /// You let go, and while the words are still on their way you give another drawing to somebody else.
    @Test func theCardIsAboutTheDrawingYourWordsWereFor() async throws {
        let desk = Desk(Self.hold), overlay = desk.state.overlay, send = desk.state.controlSocketSend
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        desk.state.droppedPhotosFolder = folder
        let actor = try #require(desk.state.actors.last)
        defer {
            ActorHoverGlanceCard.drafts[actor.id] = nil
            overlay.dismissActorHoverGlance()
            try? FileManager.default.removeItem(at: folder)
        }
        #expect(await desk.state.steerActor(actor, text: "Hello"))
        desk.told = []
        overlay.hand.layer = ({ true }, { Self.drawing })
        desk.state.talk(.keyDown)
        desk.state.talk(.keyUp)
        await desk.settles { overlay.hand.drawing != nil }
        var next = Self.drawing
        next.id = "drawing:next0000"
        let give = try #require(overlay.screenLayer.onGive)
        give(next)
        await desk.settles { desk.told.count == 1 }
        #expect(desk.told.last?.text.contains("Its name is \(next.id).") == true)
        desk.state.controlSocketSend = { _, _, _ in ["ok": false] }
        desk.hears("In green")
        await desk.settles { desk.card.isPresented }
        #expect(ActorHoverGlanceCard.drafts[actor.id] == "In green")
        desk.state.controlSocketSend = send
        #expect(await overlay.actorHoverGlance.onSendMessage?(actor, "In green") == true)
        #expect(desk.told.last?.text.hasPrefix("In green") == true && desk.told.last?.text.contains("Its name is \(Self.drawing.id).") == true)
    }

    @Test func whatYouWriteWhileItGoesStaysInTheCard() async throws {
        let desk = Desk(Self.hold), overlay = desk.state.overlay
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        desk.state.droppedPhotosFolder = folder
        let give = try #require(overlay.screenLayer.onGive)
        give(Self.drawing)
        let actor = try #require(desk.card.actor)
        defer {
            ActorHoverGlanceCard.drafts[actor.id] = nil
            overlay.dismissActorHoverGlance()
            try? FileManager.default.removeItem(at: folder)
        }
        #expect(await overlay.actorHoverGlance.onSendMessage?(actor, "Look at what I drew on screen.") == true)
        for (box, left) in [("Look at what I drew on screen. And in green", "And in green"), ("In red\nLook at what I drew on screen.", "In red"), ("Look at what I drew on screen.", "")] {
            ActorHoverGlanceCard.drafts[actor.id] = box
            #expect(ActorHoverGlanceCard.went("Look at what I drew on screen.", to: actor.id) == left && ActorHoverGlanceCard.drafts[actor.id] == (left.isEmpty ? nil : left))
        }
        ActorHoverGlanceCard.drafts[actor.id] = "And in green"
        try? await Task.sleep(for: .seconds(1.2))
        #expect(desk.card.isPresented, "you're still writing in it")
    }

    @Test func aDrawingNobodyGotIsYoursAgainAndTheCardGoesOnceItWent() async throws {
        let desk = Desk(Self.hold), overlay = desk.state.overlay
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        desk.state.droppedPhotosFolder = folder
        defer {
            overlay.dismissActorHoverGlance()
            try? FileManager.default.removeItem(at: folder)
        }
        func backAgain() -> Int { overlay.screenLayer.pendingScripts.count { $0.contains("notGiven(\"\(Self.drawing.id)\")") } }
        let give = try #require(overlay.screenLayer.onGive)
        give(Self.drawing)
        #expect(desk.card.isPresented && backAgain() == 1, "nobody has it while the card asks who gets it")
        let actor = try #require(desk.card.actor)
        #expect(await overlay.actorHoverGlance.onSendMessage?(actor, "Look at what I drew on screen.") == true)
        #expect(desk.card.isPresented, "it says that it went")
        await desk.settles { !desk.card.isPresented }
        #expect(!desk.card.isPresented && desk.told.count == 1)
        desk.state.controlSocketSend = { _, _, _ in ["ok": false] }
        give(Self.drawing)
        await desk.settles { desk.card.isPresented }
        #expect(desk.card.isPresented && backAgain() == 2)
    }

    @Test func whatYouSaidIsKeptWhenItNeverArrivesAndYouAreAtTheNextThing() async throws {
        let desk = Desk(Self.hold), hand = desk.state.overlay.hand
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        desk.state.droppedPhotosFolder = folder
        defer { try? FileManager.default.removeItem(at: folder) }
        let actor = try #require(desk.state.actors.last)
        #expect(await desk.state.steerActor(actor, text: "Hello"))
        var (isAsked, isNext) = (false, false)
        desk.state.controlSocketSend = { _, _, _ in
            isAsked = true
            while !isNext { try await Task.sleep(for: .milliseconds(5)) }
            return ["ok": false]
        }
        hand.layer = ({ true }, { Self.drawing })
        desk.state.talk(.keyDown)
        desk.state.talk(.keyUp)
        desk.hears("In green")
        await desk.settles { isAsked }
        hand.hold()
        isNext = true
        await desk.settles { ActorHoverGlanceCard.drafts[actor.id] != nil }
        #expect(ActorHoverGlanceCard.drafts[actor.id] == "In green" && !desk.card.isPresented, "the next thing isn't disturbed")
        ActorHoverGlanceCard.drafts[actor.id] = nil
    }

    @Test func twoDrawingsInARowBothArrive() async throws {
        let desk = Desk(Self.hold), overlay = desk.state.overlay
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        desk.state.droppedPhotosFolder = folder
        defer { try? FileManager.default.removeItem(at: folder) }
        let actor = try #require(desk.state.actors.last)
        #expect(await desk.state.steerActor(actor, text: "Hello"))
        desk.told = []
        var gave: [String] = []
        overlay.hand.gave = { id, _ in gave.append(id) }
        overlay.hand.look = { _, _, _ in try? await Task.sleep(for: .milliseconds(80)) }
        let give = try #require(overlay.screenLayer.onGive)
        for id in ["drawing:first000", "drawing:second00"] {
            var drawing = Self.drawing
            (drawing.id, drawing.isOnPaper) = (id, false)
            give(drawing)
            try? await Task.sleep(for: .milliseconds(20))
        }
        await desk.settles { gave.count == 2 }
        #expect(Set(gave) == ["drawing:first000", "drawing:second00"])
        #expect(gave.allSatisfy { id in desk.told.contains { $0.text.contains("Its name is \(id).") } })
    }

    @Test func theDrawingBarKnowsWhoWillGetIt() async throws {
        let desk = Desk(Self.hold), overlay = desk.state.overlay
        let layer = overlay.screenLayer
        layer.opensWindows = false
        layer.setInteractive(true)
        defer { layer.setInteractive(false) }
        let first = try #require(layer.pendingScripts.last { $0.contains("setReceiver") })
        let proposed = try #require(desk.state.actors.first)
        #expect(first.contains("data:image") && first.contains(proposed.id))
        let actor = try #require(desk.state.actors.last)
        #expect(await desk.state.steerActor(actor, text: "Please"))
        #expect(layer.pendingScripts.last { $0.contains("setReceiver") }?.contains(actor.id) == true)
        overlay.hand.gave?(Self.drawing.id, actor.id)
        #expect(layer.pendingScripts.last?.contains("given") == true && layer.pendingScripts.last?.contains(actor.id) == true)
    }

    @Test func theButtonSendsOnceAndOnlyOpensTheCardWhenNeeded() async throws {
        let desk = Desk(Self.hold), overlay = desk.state.overlay
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        desk.state.droppedPhotosFolder = folder
        defer {
            overlay.dismissActorHoverGlance()
            try? FileManager.default.removeItem(at: folder)
        }
        let give = try #require(overlay.screenLayer.onGive)
        give(Self.drawing)
        let proposed = try #require(desk.card.actor)
        #expect(desk.told.isEmpty && desk.card.isPresented && desk.card.beginning == "Look at what I drew on screen.")
        overlay.dismissActorHoverGlance()
        #expect(desk.card.beginning == nil && ActorHoverGlanceCard.drafts[proposed.id] == nil)

        let actor = try #require(desk.state.actors.last)
        #expect(await desk.state.steerActor(actor, text: "Hello"))
        desk.told = []
        var gave: [String] = []
        overlay.hand.gave = { _, id in gave.append(id) }
        give(Self.drawing)
        await desk.settles { !gave.isEmpty }
        #expect(gave == [actor.id] && desk.told.count == 1 && !desk.card.isPresented)
        #expect(desk.told.first?.text.hasPrefix("Look at what I drew on screen.\n\n[They drew") == true)

        desk.state.controlSocketSend = { _, _, _ in ["ok": true, "delivered": false] }
        give(Self.drawing)
        await desk.settles { desk.card.isPresented }
        #expect(gave == [actor.id] && desk.card.isPresented && desk.card.beginning == "Look at what I drew on screen.")
        overlay.dismissActorHoverGlance()
        #expect(ActorHoverGlanceCard.drafts[actor.id] == nil && desk.card.beginning == nil)
    }
}
