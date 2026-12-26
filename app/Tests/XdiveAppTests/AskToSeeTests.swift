import AppKit
import ScreenLookMacChrome
import SwiftUI
import Testing
@testable import XdiveApp
@testable import XdiveClient
@testable import XdiveCore

/// "May your AIs see your screen?", when it has to be asked outside the first minute. No window opens here and no service starts.
@MainActor @Suite struct AskToSeeTests {
    private final class Person {
        let state: AppState
        var question: AskToSee!
        /// The windows that were brought forward, and what the service was started with.
        var raised: [ShowPanel] = [], started: [String] = []
        var now = 100.0, isOnStage = false, madeRoom = 0

        /// `agreed`: the companies they said yes to once. Nil: nobody has asked them yet.
        @MainActor init(agreed: Set<String>? = nil) {
            state = onboardingState()
            state.consent = Disclosure.Consent(accepted: agreed)
            state.autoStartBrain = true
            state.brainURL = "ws://127.0.0.1:8765/v1/session"
            state.ensureBrain = { [unowned self] _, _ in started.append(state.brainProviderSpec) }  // never answers: no real service
            question = AskToSee(state: state, isOnStage: { [unowned self] in isOnStage }, comes: { [unowned self] in madeRoom += 1 })
            question.raise = { [unowned self] in raised.append($0) }
            question.clock = { [unowned self] in now }
            state.showDisclosure = { [unowned self] in question.ask() }
        }

        /// They wrote something that needs the yes.
        @MainActor func wish() {
            state.pendingText = ["What is on my screen?"]
            state.connect()
        }
        /// They took their time.
        @MainActor func allow() {
            now += 5
            question.allow()
        }
    }

    private var card: FirstMinuteLook.Words {
        let look: FirstMinuteLook = MacLook.current.rows()
        return look.cards["eyes"]!
    }

    @Test func itOpensOnceHoweverOftenItIsAsked() {
        let one = Person()
        one.wish()
        one.wish()
        one.state.startListening()
        #expect(one.raised.count == 3 && one.madeRoom == 3, "each time it comes forward")
        #expect(Set(one.raised.map(ObjectIdentifier.init)).count == 1, "and it is the same window")
        #expect(one.state.session == nil && one.started.isEmpty && !one.state.listening, "nothing runs before the yes")
        let window = one.raised[0]
        #expect(window.title == card.title && window.canBecomeKey && window.hasShadow && !window.styleMask.contains(.titled))
        #expect(window.appearance?.name == .darkAqua, "it is a small stage, whatever this Mac is")
        #expect(window.frame.width == 520 && window.frame.height > 300, "\(window.frame)")
    }

    @Test func theFirstMinuteAsksItselfSoNothingOpensThen() {
        let one = Person()
        one.isOnStage = true
        one.wish()
        #expect(one.raised.isEmpty && one.question.panel == nil && one.madeRoom == 0 && one.state.needsDisclosure)
        // It begins while the window is open: the window goes, and what waits is done after the yes on the stage.
        one.isOnStage = false
        one.wish()
        #expect(one.question.panel != nil)
        one.question.close()
        #expect(one.question.panel == nil && one.state.needsDisclosure && one.state.pendingText.count == 1)
        one.state.acceptDisclosure()
        #expect(one.started == ["openai:gpt-6-luna"])
    }

    @Test func itsWordsAreThoseOfTheFirstMinute() throws {
        let one = Person()
        one.wish()
        let words = one.question.words
        #expect(words.title == card.title && words.press == card.press && words.later == card.later && words.news == nil)
        #expect(words.text == card.text?.replacingOccurrences(of: "{sent}", with: one.state.disclosureText))
        #expect(try #require(words.text).contains("OpenAI"))
    }

    @Test func aNewCompanyIsAskedAboutByName() throws {
        let one = Person(agreed: ["OpenAI"])
        one.state.provider = "Anthropic"
        one.state.model = "claude-opus-5-6"
        one.state.connect()
        #expect(one.raised.count == 1 && one.state.session == nil && one.started.isEmpty)
        #expect(one.question.words.news == "New since you last agreed: Anthropic.")
        #expect(try #require(one.question.words.text).contains("Anthropic"))
        one.allow()
        #expect(one.state.disclosureAccepted && one.state.consent.covers(["OpenAI", "Anthropic"]))
        #expect(one.started.count == 1 && one.started[0].hasPrefix("anthropic:"))
    }

    /// In Settings, while everything runs.
    @Test func aCompanyPickedWhileTheyAreConnectedIsAskedAboutAtOnce() {
        let one = Person(agreed: ["OpenAI"])
        (one.state.session, one.state.status) = (ClientSession(config: SessionConfig()), .connected)
        one.state.chooseModel("Anthropic")
        #expect(one.state.session == nil && one.state.status == .off, "nothing goes on to the old one while the new one is named")
        #expect(one.raised.count == 1 && one.started.isEmpty && one.question.words.news == "New since you last agreed: Anthropic.")
        one.allow()
        #expect(one.started.count == 1 && one.started[0].hasPrefix("anthropic:"))
    }

    @Test func onlyOneAppWaitsUntilOneIsPickedAndThenSaysWhich() throws {
        let one = Person()
        one.wish()
        one.question.capture = .app
        #expect(!one.question.isPicked)
        #expect(try #require(one.question.words.text).hasSuffix(Disclosure.privateModeHint))
        one.allow()
        #expect(one.question.panel != nil && !one.state.disclosureAccepted && one.started.isEmpty, "there is nothing to say yes to yet")
        one.question.app = "Safari"
        #expect(one.question.isPicked)
        #expect(try #require(one.question.words.text).contains("Private: Safari only, shared with OpenAI when you ask."))
        #expect(one.state.captureMode == .screen && one.state.sharedApp == nil, "it becomes so with the yes")
        one.allow()
        #expect(one.state.captureMode == .app && one.state.sharedApp == "Safari")
        #expect(one.question.panel == nil && one.state.disclosureAccepted && one.started == ["openai:gpt-6-luna"])
        #expect(one.state.disclosureText.contains("Safari") && !one.state.disclosureText.contains("sends your screen"))
    }

    @Test func allowAcceptsClosesAndDoesWhatWaited() {
        let one = Person()
        one.wish()
        one.question.allow()
        #expect(one.question.panel != nil && !one.state.disclosureAccepted, "a Return that was already on its way is no yes")
        one.allow()
        #expect(one.question.panel == nil && one.state.disclosureAccepted && !one.state.needsDisclosure)
        #expect(one.started == ["openai:gpt-6-luna"] && one.state.pendingText.count == 1, "it goes out as soon as the service is there")
        one.question.allow()
        #expect(one.started.count == 1, "one yes")
    }

    /// Return is the yes while there is something to say yes to, and Esc is Later. No window has to be seen for that.
    @Test func theKeysAnswerAndAnAIsKeysDoNot() async throws {
        func press(_ key: String, _ code: UInt16, _ change: (Person) -> Void = { _ in }) async throws -> Person {
            let one = Person()
            one.wish()
            one.now += 5
            change(one)
            let window = one.raised[0]
            window.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(120))
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: code))
            _ = window.performKeyEquivalent(with: event)
            try await Task.sleep(for: .milliseconds(120))
            return one
        }
        let yes = try await press("\r", 36), later = try await press("\u{1b}", 53), off = try await press("\r", 36) { $0.question.capture = .app }
        #expect(yes.question.panel == nil && yes.state.disclosureAccepted)
        #expect(later.question.panel == nil && !later.state.disclosureAccepted && later.state.pendingText.isEmpty)
        #expect(off.question.panel != nil && !off.state.disclosureAccepted)
        let theirs = try await press("\r", 36) { one in
            let made = CGEvent(keyboardEventSource: nil, virtualKey: 36, keyDown: true)
            made?.setIntegerValueField(.eventSourceUserData, value: Xdive.eventTag)
            one.question.pressed = { made }
        }
        #expect(theirs.question.panel != nil && !theirs.state.disclosureAccepted, "an AI can't say yes for them")
    }

    @Test func laterGivesUpWhatWaitedAndNobodyIsAskedAgainByItself() {
        let one = Person(agreed: ["OpenAI"])
        one.state.provider = "Anthropic"
        one.wish()
        one.question.capture = .app
        one.question.app = "Safari"
        one.raised[0].cancelOperation(nil)  // Esc
        #expect(one.question.panel == nil && one.state.pendingText.isEmpty && !one.state.needsDisclosure && !one.state.wantsLive)
        #expect(!one.state.disclosureAccepted && one.state.session == nil && one.state.status == .off)
        #expect(one.state.captureMode == .screen && one.state.sharedApp == nil, "nothing of it is kept")
        #expect(one.state.overlay.model.state == .error && one.state.overlay.model.labelText == "Nothing was sent")
        #expect(one.started == ["fake:demo"], "everybody at work still has a cursor")
        one.state.connect()
        #expect(one.raised.count == 1 && one.state.session == nil && !one.state.needsDisclosure)
        #expect(one.started.allSatisfy { $0 == "fake:demo" } && one.state.brainAccounts.isEmpty)
        // They want something again.
        one.wish()
        #expect(one.raised.count == 2 && one.question.panel != nil)
        #expect(one.question.capture == .screen, "it starts from what is so")
        one.allow()
        #expect(one.state.putOff.isEmpty && one.started.last?.hasPrefix("anthropic:") == true)
    }

    /// An AI wants to look for what they asked it, and may not yet.
    @Test func anAIThatWantsToLookIsAskedAboutAtOnceByItsName() throws {
        let one = Person()
        one.state.handleCoordinatorActivityEvent(type: "actors:updated", payload: ["actors": [["id": "mcp_juno", "name": "Juno", "provider": "claude"]]])
        func wants() { one.state.handleCoordinatorActivityEvent(type: "ai:wants", payload: ["what": "look", "actor": ["id": "mcp_juno", "name": "Juno"]]) }
        wants()
        wants()
        #expect(Set(one.raised.map(ObjectIdentifier.init)).count == 1 && one.question.panel != nil, "one window, however often it looks")
        #expect(one.question.whoWants?.name == "Juno" && one.question.words.news == "Juno needs it for what you asked.")
        // After "Later" nobody asks again, until they write to an AI the next time.
        one.question.later()
        let asked = one.raised.count
        wants()
        #expect(one.raised.count == asked && one.question.panel == nil && one.state.wantsToLook == nil)
        // The first minute asks when it's time for that.
        let inIt = Person()
        inIt.state.firstMinuteBeat = "hi"
        inIt.state.handleCoordinatorActivityEvent(type: "ai:wants", payload: ["what": "look", "actor": ["id": "mcp_juno"]])
        #expect(inIt.raised.isEmpty && !inIt.state.needsDisclosure)
        // The yes opens the session. The service tells the AI, and it goes on.
        let agrees = Person()
        agrees.state.aiWantsToLook("mcp_juno")
        agrees.allow()
        #expect(agrees.state.disclosureAccepted && agrees.state.wantsToLook == nil && !agrees.started.isEmpty)
        agrees.state.aiWantsToLook("mcp_juno")
        #expect(agrees.question.panel == nil, "there is nothing left to ask")
    }

    @Test func laterEndsTheFirstTryAndSaysWhy() {
        let one = Person()
        one.state.useDemoModel()
        one.state.runDemo()
        #expect(one.raised.count == 1 && one.state.demo == .running)
        one.question.later()
        #expect(one.state.demo == .failed(CompanionNotice.nothingSent.full) && one.state.forcedMode == nil && one.state.pendingText.isEmpty)
        #expect(CompanionNotice.nothingSent.short.count <= CompanionNotice.limit)
    }

    /// Another company listens while Live is on.
    @Test func laterToLiveAloneLeavesTheRestAsItIs() {
        let one = Person(agreed: ["OpenAI"]), session = ClientSession(config: SessionConfig())
        (one.state.session, one.state.status) = (session, .connected)
        one.state.brainReportsVoiceLocal = false
        one.state.setLive(true)
        #expect(one.raised.count == 1 && one.state.wantsLive && !one.state.live)
        #expect(one.state.disclosureNewLine?.contains("Google") == true)
        one.question.later()
        #expect(!one.state.wantsLive && !one.state.live && one.state.disclosureAccepted && one.state.putOff.isEmpty)
        #expect(one.state.session === session && one.state.status == .connected)
    }

    /// The service itself says that another company gets something: once is enough to ask.
    @Test func aCompanyTheServiceReportsIsNotAskedAboutTwice() {
        let one = Person(agreed: [])
        one.state.provider = "Local"
        one.state.model = "qwen2.5vl:7b"
        func connected() {
            let session = ClientSession(config: SessionConfig())
            (one.state.session, one.state.status) = (session, .connecting)
            one.state.wire(session)
            session.events.connected(SessionCreated(session: "s", provider: "ollama:qwen2.5vl:7b", decider: "openai:gpt-6-luna", stt: "off", voice_local: true))
        }
        connected()
        #expect(one.raised.count == 1 && one.state.session == nil)
        #expect(one.state.disclosureNewLine == "New since you last agreed: OpenAI.")
        one.question.later()
        connected()
        #expect(one.raised.count == 1 && one.state.session == nil && one.state.status == .off && !one.state.needsDisclosure)
    }

    @Test func whoPicksACompanyTheyAgreedToIsConnectedAgain() async throws {
        let one = Person(agreed: ["OpenAI"])
        one.state.provider = "Anthropic"
        one.state.connect()
        one.question.later()
        #expect(one.started == ["fake:demo"] && one.state.servesOnly)
        one.state.brainIsRunning = { true }
        one.state.chooseModel("OpenAI")
        for _ in 0..<100 where one.started.count < 2 { try await Task.sleep(for: .milliseconds(20)) }
        #expect(one.started.count == 2 && one.started.last?.hasPrefix("openai:") == true && one.raised.count == 1)
    }

    /// `SelfTest` holds a release to this.
    @Test func theSelfTestsGateStillHolds() {
        let one = Person()
        var asked = 0
        one.state.showDisclosure = { asked += 1 }
        one.state.useDemoModel()
        one.state.runDemo()
        #expect(!one.state.disclosureAccepted && one.state.session == nil && !one.state.brain.running && one.state.brain.lastCommand == nil)
        #expect(one.state.needsDisclosure && asked == 1 && one.started.isEmpty)
        one.state.acceptDisclosure()
        #expect(one.started == ["fake:demo"] && one.state.demo == .running)
    }

    /// Three companies at once, all of them new.
    @Test func theLongestWordsStayInTheWindow() throws {
        let one = Person(agreed: []), look: BigQuestionLook = MacLook.current.rows()
        one.wish()
        let window = one.raised[0]
        func fits() -> CGSize { NSHostingView(rootView: AskToSeeView(question: one.question, state: one.state)).fittingSize }
        #expect(window.frame.size == fits())
        one.state.brainReportsSpecs = ["anthropic:claude-opus-5-6", "openrouter:google/gemini-3.1-flash-lite"]
        #expect(one.state.shownRecipients.count == 3)
        let long = fits()
        #expect(long.width == look.card.width && long.height > window.frame.height && long.height < 680, "\(long)")
        // The choice and the scene are as wide as the words at most.
        let own: AskToSeeLook = MacLook.current.rows(), free = look.card.width - 2 * look.card.side
        #expect(own.scene.wide <= free && own.choice.wide + own.choice.appWide + 10 <= free)
    }
}
