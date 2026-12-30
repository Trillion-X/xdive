import AppKit
import Network
import Testing
@testable import XdiveApp
@testable import XdiveClient
@testable import XdiveCore

/// Before a new person agreed to what is sent, only the service runs, without a key, so that everybody at work has a cursor. Everything else waits for their yes.
@MainActor @Suite struct ServeOnlyTests {
    private func newPerson() -> (state: AppState, started: () -> [String]) {
        let state = onboardingState()
        state.consent = Disclosure.Consent()  // nothing agreed to yet
        state.autoStartBrain = true
        state.brainURL = "ws://127.0.0.1:8765/v1/session"
        var started: [String] = []
        state.ensureBrain = { [unowned state] _, _ in started.append(state.servesOnly ? "serves" : "runs") }  // never answers: no real service
        return (state, { started })
    }

    /// An AI that is here, on the connection it has now and those it had before.
    private func juno(_ connections: [String]) -> ActorSeen {
        ActorSeen(id: connections[0], name: "Juno", voice: nil, working_on: nil, speaking: false, provider: "gemini", on_call: true, canonicalKey: "session:chat-1", lifecycle: "active", sessionId: "chat-1", connections: connections)
    }

    /// Juno says it, and the stage is looked at until it stands there. Looks are counted and not seconds: on a busy Mac a minute can lie
    /// between two of them.
    private func says(_ words: String, over connection: String, _ state: AppState, _ world: FirstMinuteInApp) async throws -> String? {
        state.handleCoordinatorActivityEvent(type: "desk:event", payload: ["event": ["id": "\(words) \(BuddyModel.now)", "mine": false, "speaker_id": connection, "speaker_name": "Juno", "text": words, "modality": "voice", "partial": false]])
        try await Task.sleep(for: .milliseconds(50))  // nobody has looked since the list changed
        for _ in 0..<2000 where world.somebody?.says != words {
            world.stand(.them(at: CGPoint(x: 735, y: 370), size: 2.3))
            state.overlay.cursors.step(pointer: CGPoint(x: 20, y: 900), now: BuddyModel.now)
            try await Task.sleep(for: .milliseconds(5))
        }
        return world.somebody?.says
    }

    /// Whether it may search the web has nothing to do with their screen. So an AI can ask that before they have agreed to anything.
    @Test func beforeTheConsentAnAICanAskThemAndHearsTheAnswer() async throws {
        let (state, _) = newPerson()
        var told: [[String: Any]] = []
        state.controlSocketSend = { _, request, _ in
            told.append(request)
            return ["handled": true, "value": ["ok": true]]
        }
        func hears(_ type: String, _ data: [String: Any]) { state.handleCoordinatorActivityEvent(type: type, payload: ["data": data]) }
        let question: [String: Any] = ["confirm_id": "cfm_1", "summary": "search the web.\nweather tomorrow", "who": "Juno", "countdown_s": 120.0, "stays": true]
        hears("confirm.request", question)
        let asks = try #require(state.overlay.model.confirm)
        #expect(asks.words == "Juno wants to search the web." && asks.exactly == "weather tomorrow" && asks.total > 119, "it stands as long as the AI waits")
        state.overlay.model.clock = { asks.start + 1 }
        state.overlay.model.injectedReason = { nil }
        state.overlay.model.onConfirm = { _, _ in Issue.record("a session that came meanwhile knows nothing of this question") }
        state.overlay.model.answerConfirm(true, source: .click)
        for _ in 0..<1000 where told.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        #expect(told.first?["op"] as? String == "confirm_reply" && told.first?["confirm_id"] as? String == "cfm_1" && told.first?["approved"] as? Bool == true)
        #expect(state.session == nil && !state.disclosureAccepted && state.overlay.model.confirm == nil)
        // It no longer waits: then nobody is asked any more.
        hears("confirm.request", question)
        hears("confirm.withdrawn", ["confirm_id": "cfm_1"])
        #expect(state.overlay.model.confirm == nil)
    }

    @Test func beforeTheConsentTheServiceRunsWithoutAKeyAndNoSessionOpens() {
        let (state, started) = newPerson()
        var asked = 0
        state.showDisclosure = { asked += 1 }
        state.serveOnly()
        #expect(started() == ["serves"])
        #expect(state.brainAccounts.isEmpty, "no key is read for it")
        #expect(state.session == nil && state.status == .off)
        // A key saved meanwhile starts nothing and asks nothing.
        state.brainIsRunning = { true }
        state.keySaved()
        #expect(started() == ["serves"])
        #expect(state.session == nil && !state.needsDisclosure && asked == 0)
    }

    /// The way `--self-test` goes in the finished app: the service alone, then the person's yes, then a session.
    @Test func theSelfTestGetsFromTheServiceAloneToASession() {
        let (state, started) = newPerson()
        state.connect()
        #expect(started() == ["serves"] && SelfTest.nobodySeesAnything(state))
        state.letAIsSee(true)
        #expect(started() == ["serves", "runs"] && state.status == .connecting && !SelfTest.nobodySeesAnything(state))
    }

    @Test func everythingElseAsksFirst() {
        let (state, started) = newPerson()
        var asked = 0
        state.showDisclosure = { asked += 1 }
        state.serveOnly()
        // What you write goes to your AIs as words, and opens nothing.
        state.ask("What is on my screen?")
        #expect(asked == 0 && state.session == nil)
        state.startListening()
        #expect(asked == 1 && state.needsDisclosure && state.session == nil && !state.listening)
        #expect(started() == ["serves"])
    }

    /// Somebody who has used xdive before updates it: their Mac stays silent and bright, and xdive goes straight to work.
    @Test func afterAnUpdateNothingPlaysByItself() {
        let new = newPerson().state
        #expect(new.start == .firstMinute(from: nil))
        new.firstMinuteBeat = "eyes"
        #expect(new.start == .firstMinute(from: "eyes"), "it goes on where macOS closed xdive")
        // What every version so far left behind when somebody was through with its setup.
        let suite = "ai.xdive.app.after-an-update", store = UserDefaults(suiteName: suite)!
        store.removePersistentDomain(forName: suite)
        store.set(true, forKey: "onboarded")
        store.set("OpenAI", forKey: "provider")
        store.set("gpt-6-luna", forKey: "model")
        let state = AppState(store: store)
        state.keyIsSaved = { _ in false }
        #expect(state.start == .work)
        state.firstMinuteBeat = "eyes"  // also when they ended it in the middle after asking for it
        #expect(state.start == .work)
        // What they agreed to still counts, and only another company brings a question.
        state.consent = Disclosure.Consent(accepted: ["somebody else"])
        state.ensureBrain = { _, _ in }
        var asked = 0
        state.showDisclosure = { asked += 1 }
        state.connect()
        #expect(asked == 0 && !state.needsDisclosure)
        state.connected(["speech": "OpenAI"])
        #expect(asked == 1 && state.needsDisclosure && state.session == nil)
    }

    /// An AI's pictures, lists, clicks and marks all go through a session (`without_the_persons_yes…` in computer_rpc/tests.rs), and every picture xdive takes
    /// itself through `ScreenCapturer.screenContent`. Until the yes there is no session, and that is shut.
    @Test func nothingOnTheScreenIsSeenOrGivenAwayBeforeTheYes() {
        let (state, started) = newPerson()
        var told: [Bool] = []
        state.letScreenBeSeen = { told.append($0) }
        state.serveOnly()
        state.connect()
        state.captureMode = .app
        state.privateApp = "Safari"
        state.ask("What is on my screen?")
        state.startListening()
        #expect(state.session == nil && !told.contains(true))
        #expect(Set(started()) == ["serves"] && state.brainAccounts.isEmpty, "nobody is there to send it to")
        state.acceptDisclosure()
        #expect(told == [true])
        // Who had agreed before is seen from the start on. A new company alone shuts nothing on this Mac, but it gets no session.
        state.consent = Disclosure.Consent()
        #expect(told == [true, false])
    }

    @Test func anInjectedPressCannotGiveScreenAccess() {
        let (state, started) = newPerson()
        state.isReplayedInput = { true }
        state.letAIsSee(true)
        #expect(state.consent.accepted == nil && started().isEmpty)
    }

    /// The service that ran with the person's keys ends with their yes, and one without any takes its place.
    @Test func takingTheYesBackTakesTheKeysAway() {
        let (state, started) = newPerson()
        state.letAIsSee(true)
        state.brainIsRunning = { true }
        state.letAIsSee(false)
        #expect(started() == ["runs", "serves"] && state.servesOnly && state.brainAccounts.isEmpty)
    }

    /// Settings > "What AIs see and know". Off ends what looks at the screen at once. Nothing but the person turns it on again.
    @Test func theYesCanBeTakenBack() {
        let (state, started) = newPerson()
        var told: [Bool] = [], asked = 0
        state.letScreenBeSeen = { told.append($0) }
        state.showDisclosure = { asked += 1 }
        state.letAIsSee(true)
        #expect(told == [true] && state.disclosureAccepted && started() == ["runs"])
        #expect(asked == 0, "the switch is the yes")

        state.session = ClientSession(config: SessionConfig())
        (state.listening, state.pendingText) = (true, ["What is on my screen?"])
        state.letAIsSee(false)
        #expect(told == [true, false] && state.consent == Disclosure.Consent())
        #expect(state.session == nil && state.status == .off && !state.listening && !state.live)
        #expect(started() == ["runs", "serves"] && state.brainAccounts.isEmpty, "everybody at work keeps a cursor")
        #expect(asked == 0 && !state.needsDisclosure, "nobody asks right after a no")

        // Whatever connects by itself, and the next start of the app.
        state.connect()
        state.keySaved()
        state.captureMode = .app
        #expect(told == [true, false] && asked == 0 && state.session == nil)
        #expect(AppState(store: UserDefaults(suiteName: "ai.xdive.app.onboarding-tests")!).consent.accepted == nil)
        // The next thing that needs the screen asks again.
        state.startListening()
        #expect(asked == 1 && state.needsDisclosure && !state.listening && state.session == nil)
    }

    /// The next start of the app, a closed window, a changed setting: xdive connects by itself, and nobody asked for anything.
    @Test func whoSaidLaterIsLeftInPeaceAndStillSeesTheirAIs() {
        let (state, started) = newPerson()
        var asked = 0
        state.showDisclosure = { asked += 1 }
        state.connect()
        #expect(asked == 0 && !state.needsDisclosure && state.session == nil && state.status == .off)
        #expect(started() == ["serves"] && state.brainAccounts.isEmpty, "everybody at work has a cursor")
    }

    /// Without the yes no session opens, and AIs can come all the same. So nothing says that xdive is off, unless its service really is.
    @Test func beforeTheYesItIsReadyForAnAI() {
        let (state, _) = newPerson()
        var service = BrainProcess.Outcome.started
        state.ensureBrain = { _, done in done(service) }
        state.decisionsTransport = { _ in throw URLError(.cannotConnectToHost) }  // no real service is asked who is here
        #expect(PopoverView(state: state).isCutOff && !state.letsAIsIn)
        state.connect()
        #expect(state.session == nil && state.status == .off && !state.disclosureAccepted)
        #expect(!PopoverView(state: state).isCutOff && state.letsAIsIn)
        service = .failed("Its port is taken.")
        state.connect()
        #expect(PopoverView(state: state).isCutOff && !state.letsAIsIn)
    }

    /// The service can end while it is alone. Then no AI can come. xdive says so and starts it again, and nobody has to do anything.
    @Test func itIsReadyOnlyWhileTheServiceIsThere() async throws {
        let (state, _) = newPerson(), service = try await ServiceLine()
        var starts = 0
        state.ensureBrain = { _, done in
            starts += 1
            done(.started)
        }
        state.decisionsBaseURLOverride = URL(string: "http://127.0.0.1:\(service.port)/")
        func isThere(_ there: Bool) async throws -> Bool {
            for _ in 0..<1500 where PopoverView(state: state).isCutOff == there { try await Task.sleep(for: .milliseconds(10)) }
            return PopoverView(state: state).isCutOff != there && state.letsAIsIn == there
        }
        state.connect()
        #expect(try await isThere(true))
        for _ in 0..<500 where !service.isHeard { try await Task.sleep(for: .milliseconds(10)) }
        #expect(starts == 1)
        service.end()
        #expect(try await isThere(false))
        let next = try await ServiceLine(port: service.port)
        #expect(try await isThere(true))
        #expect(starts > 1, "it was started again")
        next.end()
    }

    /// One that ends over and over doesn't keep the Mac busy, and one that somebody runs themselves is only listened for.
    @Test func aServiceThatKeepsEndingIsStartedAgainMoreAndMoreSlowly() async throws {
        for (startsIt, expected) in [(true, [0, 1, 2, 4, 8, 16, 32, 60, 60, 60]), (false, Array(repeating: 2.0, count: 10))] {
            let (state, _) = newPerson(), gone = try await ServiceLine()
            gone.end()
            var starts = 0, pauses: [Double] = []
            state.ensureBrain = { _, done in
                starts += 1
                done(.started)
            }
            state.decisionsBaseURLOverride = URL(string: "http://127.0.0.1:\(gone.port)/")
            state.autoStartBrain = startsIt
            state.scheduleReconnect = { pause, work in
                pauses.append(pause)
                if pauses.count < 10 { DispatchQueue.main.async(execute: work) }
            }
            state.serveOnly()
            state.hearWhoIsHere()
            for _ in 0..<2000 where pauses.count < 10 { try await Task.sleep(for: .milliseconds(10)) }
            #expect(pauses == expected)
            #expect(starts == (startsIt ? 10 : 0))
        }
    }

    @Test func afterItTheServiceGetsWhatThePersonChose() {
        let (state, started) = newPerson()
        state.serveOnly()
        state.acceptDisclosure()
        #expect(started() == ["serves"], "a yes alone starts nothing")
        state.serveOnly(false)
        state.connect()
        #expect(started() == ["serves", "runs"])
        #expect(!state.brainAccounts.isEmpty)
    }

    @Test func aServiceThePersonRunsThemselvesIsLeftAlone() {
        let (state, started) = newPerson()
        state.autoStartBrain = false
        state.serveOnly()
        #expect(started().isEmpty)
        let (other, begun) = newPerson()
        other.brainURL = "wss://brain.example.com/v1/session"
        other.serveOnly()
        #expect(begun().isEmpty, "never one on another computer")
    }

    /// The self-test's session.
    @Test func aSessionWithoutCaptureCapturesNothing() {
        var base = SessionConfig()
        (base.captureEnabled, base.inputTap, base.flyToTargets, base.speakLive) = (true, true, true, true)
        let quiet = AppState.withoutCapture(base)
        #expect(!quiet.captureEnabled && quiet.blankFrames, "plain gray frames, and no Screen Recording")
        #expect(!quiet.inputTap && !quiet.flyToTargets && !quiet.speakLive)
    }

    // MARK: The first minute on this computer

    @Test func itOnlyGoesLiveWhenTheEyesAreOverAndThePersonAgreed() {
        let (state, started) = newPerson()
        let world = FirstMinuteInApp(state: state)
        #expect(started() == ["serves"] && state.servesOnly)
        #expect(world.sent == state.disclosureText && !world.facts.agreed)
        world.remember(.voice)
        #expect(started().count == 1, "nobody agreed yet")
        world.agree()
        #expect(world.facts.agreed)
        world.remember(.eyes)
        #expect(started().count == 1, "macOS may still close it")
        world.remember(.voice)
        #expect(started() == ["serves", "runs"] && !state.servesOnly)
        #expect(state.firstMinuteBeat == "voice")
        world.remember(nil)
        #expect(started().count == 2 && state.firstMinuteBeat == nil)
    }

    /// Whoever closed xdive in the middle of the tour has said yes long ago. Opened again, their company is there for it.
    @Test func whoComesBackInTheMiddleOfTheTourHasTheirCompanyAtOnce() {
        let (state, started) = newPerson(), world = FirstMinuteInApp(state: state)
        world.agree()
        world.goesOn(from: .hi)
        #expect(started().count == 1, "macOS may still close it")
        world.goesOn(from: .round)
        #expect(started().count == 2 && !state.servesOnly)
    }

    /// The steps and a tour look several times a second, and on a busy Mac the answer takes a while. Nobody waits for it, and what
    /// somebody has just allowed still arrives.
    @Test func nobodyWaitsForMacOSWhileTheyAreShownRound() async throws {
        let (state, _) = newPerson(), mac = BusyMac()
        state.consent = Disclosure.Consent(accepted: Set(state.recipients))
        state.readPermissions = mac.answer
        let steps = FirstMinuteInApp(state: state), tour = TourInApp(state: state, icon: { nil }, click: {}, popover: { nil }, room: { nil }) {}
        #expect(mac.waitedFor == 2, "each asks once before it begins")
        func shown() -> [Bool] {
            let (first, then) = (steps.facts, tour.facts)
            return [first.hands, first.eyes, then["hands"] == .yes(true), then["eyes"] == .yes(true), then["ears"] == .yes(true)]
        }
        #expect(shown() == Array(repeating: false, count: 5))
        mac.allows()
        for _ in 0..<1000 where shown().contains(false) { try await Task.sleep(for: .milliseconds(20)) }
        #expect(shown() == Array(repeating: true, count: 5))
        #expect(mac.waitedFor == 2 && mac.asked > 2)
    }

    @Test func whoHasJustComeIsHeardOnlyWhileTheyHoldTheKeys() throws {
        let rows = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Resources/talk-modes.json"), modes = TalkModes.load(shipped: rows, user: URL(fileURLWithPath: "/nonexistent/talk-modes.json"))
        let (state, _) = newPerson(), hold = try #require(modes.first { $0.stops.contains(.keyUp) })
        state.talkModes = modes
        _ = FirstMinuteInApp(state: state)
        #expect(state.talkMode.id == hold.id && state.talkMode.keeps_listening != true)
        // What somebody chose stays.
        let (old, _) = newPerson(), other = try #require(modes.first { $0.id != hold.id })
        old.talkModes = modes
        old.companion.talkMode = other.id
        _ = FirstMinuteInApp(state: old)
        #expect(old.talkMode.id == other.id)
    }

    @Test func itCallsYouByYourName() {
        #expect(FirstMinuteInApp.name(saved: "Maya Lin", account: "Jordan Rivera") == "Maya Lin")
        #expect(FirstMinuteInApp.name(saved: "Primary Profile", account: " Jordan Rivera ") == "Jordan Rivera")
        for nobody in ["System Administrator", "root", "admin", "Guest User", "  "] {
            #expect(FirstMinuteInApp.name(saved: "", account: nobody).isEmpty, "\(nobody) is nobody's name")
        }
        let (state, _) = newPerson()
        state.activeProfileName = "Maya R. Lin"
        #expect(FirstMinuteInApp(state: state).person == "Maya")
    }

    /// Its own cursor, big and in the light, waiting for a click though it is done. Nobody else walks about there, and then all are back.
    @Test func whoeverIsHereStandsBigOnTheStageAndNobodyElse() throws {
        let (state, _) = newPerson(), world = FirstMinuteInApp(state: state), cursors = state.overlay.cursors
        var now = BuddyModel.now
        func pass(_ seconds: Double) {
            let end = now + seconds
            while now < end {
                now += 1 / 60
                cursors.step(pointer: CGPoint(x: 20, y: 900), now: now)
            }
        }
        func row(_ name: String, _ state: String) -> AIAtWork { AIAtWork(id: "chat-\(name)", state: state, say: state == "working" ? "Editing code" : "Done", since_ms: Date().timeIntervalSince1970 * 1000, windows: ["Chat"]) }
        cursors.know(["Juno", "Neon"].map { ActorSeen(id: "present:\($0)", name: $0, voice: nil, working_on: nil, speaking: false, provider: "claude", on_call: true, lifecycle: "active", sessionId: "chat-\($0)") }, connected: [])
        let screen = CGRect(x: 0, y: 0, width: 1470, height: 956)
        cursors.saw(CursorDesk(screens: [.init(bounds: screen, free: screen)], windows: [.init(id: 1, pid: 10, owner: "Chat", frame: CGRect(x: 100, y: 100, width: 900, height: 700))]), now: now)
        #expect(!world.facts.somebodyIsHere)
        cursors.hear([row("Juno", "working"), row("Neon", "working")], now: now)
        pass(1)
        let name = try #require(world.somebody?.name), other = name == "Juno" ? "Neon" : "Juno"
        cursors.hear([row(name, "finished"), row(other, "working")], now: now)
        for _ in 0..<100 {
            world.stand(.them(at: CGPoint(x: 735, y: 370), size: 2.3))
            pass(0.4)
        }
        let at = try #require(world.somebody?.at)
        #expect(cursors.shown.map(\.name) == [name] && cursors.shown[0].size == 2.3 && abs(at.midX - 735) <= 2 && abs(at.midY - 370) <= 2, "\(at)")
        #expect(state.overlay.appearance?.name == .darkAqua, "the stage is dark, whatever this Mac is")
        world.stand(.nobody)
        pass(1)
        #expect(cursors.shown.isEmpty && world.facts.somebodyIsHere, "they are still in the room")
        world.stand(nil)
        pass(1)
        #expect(cursors.shown.map(\.name) == [other] && cursors.shown[0].size == 1 && state.overlay.appearance == state.appearanceMode.nsAppearance)
    }

    /// Once a session is open the list of who is here comes every few seconds, so xdive knows of the AI's next connection before its
    /// answer comes. That comes over the connection it was asked over, or over the new one, and maybe before the guide looks again. It
    /// stands at the cursor on the stage all the same, and not in the corner, which nobody sees there.
    @Test(arguments: ["first", "second"]) func whatTheyAnswerIsSeenOnTheStageAlsoOverANewConnection(_ over: String) async throws {
        let (state, _) = newPerson(), world = FirstMinuteInApp(state: state), cursors = state.overlay.cursors
        state.decisionsTransport = { _ in throw URLError(.cannotConnectToHost) }
        var corner: [String] = []
        state.onPeerMessageToast = { _, _, _, _, _, _, words in corner.append(words) }
        let screen = CGRect(x: 0, y: 0, width: 1470, height: 956)
        cursors.saw(CursorDesk(screens: [.init(bounds: screen, free: screen)], windows: []), now: BuddyModel.now)
        state.actors = [juno(["first"])]
        #expect(try await says("Hi Sam!", over: "first", state, world) == "Hi Sam!")
        let key = try #require(world.somebody?.actorId)
        cursors.answered("first")
        state.actors = [juno(["second", "first"])]
        #expect(try await says("What would you like to start with?", over: over, state, world) == "What would you like to start with?" && corner.isEmpty)
        // For the guide it is the one they wrote to, and what they write next goes to the connection there is now.
        #expect(world.somebody?.actorId == key)
        var sent: [String] = []
        state.overlay.actorActions.onSendMessage = { actor, words in
            sent.append("\(actor.id): \(words)")
            return true
        }
        #expect(await world.write("Let's go.", to: key))
        #expect(sent == ["second: Let's go."])
    }

    /// The yes starts the service anew. An answer that is still on its way would be lost with that, so it's waited for, but never into the tour.
    /// "Hi Sam!" is what Juno said before, and an answer all the same.
    @Test(arguments: ["Your photos?", "Hi Sam!", nil]) func theYesCutsOffNoAnswer(answer: String?) async throws {
        let (state, started) = newPerson()
        state.decisionsTransport = { _ in throw URLError(.cannotConnectToHost) }
        state.overlay.actorActions.onSendMessage = { _, _ in true }
        let world = FirstMinuteInApp(state: state), cursors = state.overlay.cursors, guide = FirstMinuteGuide(world: world)
        world.tell(guide)
        let screen = CGRect(x: 0, y: 0, width: 1470, height: 956)
        cursors.saw(CursorDesk(screens: [.init(bounds: screen, free: screen)], windows: []), now: BuddyModel.now)
        state.actors = [juno(["one"])]
        #expect(try await says("Hi Sam!", over: "one", state, world) == "Hi Sam!")
        let key = try #require(world.somebody?.actorId)
        #expect(await world.write("Hi! What first?", to: key))
        world.agree()
        world.remember(.voice)
        _ = world.facts
        #expect(started() == ["serves"], "Juno is still writing")
        if let answer { #expect(try await says(answer, over: "one", state, world) == answer) } else { world.remember(.round) }
        _ = world.facts
        #expect(started() == ["serves", "runs"])
    }

    /// The first minute asks for their screen in its own step, and an AI waits for that. After it nobody is asked, and nobody waits.
    @Test func inTheFirstMinuteAnAIWaitsOnlyForItsOwnStep() async throws {
        let (state, _) = newPerson(), world = FirstMinuteInApp(state: state)
        var told = 0, asked = 0
        state.showDisclosure = { asked += 1 }
        state.controlSocketSend = { @MainActor _, what, _ in
            if what["op"] as? String == "look_later" { told += 1 }
            return [:]
        }
        state.isShownRound = true
        state.aiWantsToLook("mcp_juno")  // while the film runs
        for beat in [FirstMinute.Beat.hello, .hi, .eyes] {
            world.remember(beat)
            state.aiWantsToLook("mcp_juno")
        }
        try await Task.sleep(for: .milliseconds(100))
        #expect(told == 0, "it is asked for soon")
        world.remember(.voice)
        for _ in 0..<1000 where told < 1 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(told == 1, "they said Later")
        world.remember(.round)
        state.aiWantsToLook("mcp_theo")  // for what they asked it in the tour
        for _ in 0..<1000 where told < 2 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(told == 2 && asked == 0)
    }

    /// The service starts nobody for a kind of trigger it doesn't know (the kinds stand in `flow_dispatch.rs`), and one more for each
    /// name of somebody who is here. The one who comes stays in the room.
    @Test func oneAIIsStartedAndNobodyElse() throws {
        let app = AIApp(try #require(HarnessCatalog.loadOrDefault().first)), ask = FirstMinuteInApp.toStart(app, in: "/tmp/hello", "Say hi to Ada.")
        #expect(ask["op"] as? String == "trigger" && ask["harness"] as? String == app.id && ask["text"] as? String == "Say hi to Ada.")
        #expect(ask["modality"] == nil && (ask["target_actors"] as? [String])?.count == 1 && ask["stays"] as? Bool == true)
    }

    @Test func theLineThatCallsAnAICanBeRunAsItIs() throws {
        final class Kept: PasteboardWriting {
            var text = ""
            func write(_ text: String) -> Bool { self.text = text; return true }
        }
        let (state, _) = newPerson(), kept = Kept()
        state.pasteboard = kept
        FirstMinuteInApp(state: state).copyTheCall()
        #expect(kept.text.hasSuffix("/Contents/MacOS/xdive-service say \"Hi\" --wait_s 60") && !kept.text.contains("{"), "\(kept.text)")
    }
}

/// The service's line to the app, made up here: it says that nobody is here, and it can end.
private final class ServiceLine: @unchecked Sendable {
    let port: UInt16
    private let door: NWListener
    private let lock = NSLock()
    private var lines: [NWConnection] = []

    init(port: UInt16 = 0) async throws {
        let how = NWParameters.tcp
        how.requiredInterfaceType = .loopback
        how.allowLocalEndpointReuse = true
        how.defaultProtocolStack.applicationProtocols.insert(NWProtocolWebSocket.Options(), at: 0)
        let door = try NWListener(using: how, on: NWEndpoint.Port(rawValue: port) ?? .any)
        self.door = door
        self.port = await withCheckedContinuation { next in
            door.stateUpdateHandler = { if case .ready = $0 { door.stateUpdateHandler = nil; next.resume(returning: door.port!.rawValue) } }
            door.newConnectionHandler = { _ in }
            door.start(queue: .global())
        }
        door.newConnectionHandler = { [weak self] line in
            line.start(queue: .global())
            let said = NWConnection.ContentContext(identifier: "state", metadata: [NWProtocolWebSocket.Metadata(opcode: .text)])
            line.send(content: Data(#"{"type": "state", "actors": []}"#.utf8), contentContext: said, completion: .contentProcessed { [weak self] why in
                guard why == nil else { return }
                self?.lock.withLock { self?.lines.append(line) }
            })
        }
    }

    var isHeard: Bool { lock.withLock { !lines.isEmpty } }

    func end() {
        door.cancel()
        lock.withLock { lines }.forEach { $0.forceCancel() }
    }
}

/// macOS when much is going on: it says what is allowed after a while.
private final class BusyMac: @unchecked Sendable {
    private let lock = NSLock()
    private var isAllowed = false, times = (all: 0, onMain: 0)
    /// How often it was asked, and how often everything stood still until the answer came.
    var asked: Int { lock.withLock { times.all } }
    var waitedFor: Int { lock.withLock { times.onMain } }

    func allows() { lock.withLock { isAllowed = true } }

    func answer() -> InputReadiness.Permissions {
        Thread.sleep(forTimeInterval: 0.1)
        return lock.withLock {
            times = (times.all + 1, times.onMain + (Thread.isMainThread ? 1 : 0))
            return .init(screenRecording: isAllowed, accessibility: isAllowed, microphone: isAllowed ? .allowed : .denied)
        }
    }
}
