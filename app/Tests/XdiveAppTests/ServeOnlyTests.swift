import Foundation
import Testing
@testable import XdiveApp
@testable import XdiveClient
@testable import XdiveCore

/// Before a new person agreed to what is sent, only the service runs, without a key, so that everybody at work has a cursor. Everything else waits for their yes.
@MainActor @Suite struct ServeOnlyTests {
    private func newPerson(loginItem: LaunchAtLogin = LaunchAtLogin()) -> (state: AppState, started: () -> [String]) {
        let state = onboardingState(loginItem: loginItem)
        state.consent = Disclosure.Consent()  // nothing agreed to yet
        state.autoStartBrain = true
        state.brainURL = "ws://127.0.0.1:8765/v1/session"
        var started: [String] = []
        state.ensureBrain = { [unowned state] _, _ in started.append(state.brainProviderSpec) }  // never answers: no real service
        return (state, { started })
    }

    @Test func beforeTheConsentTheServiceRunsWithoutAKeyAndNoSessionOpens() {
        let (state, started) = newPerson()
        var asked = 0
        state.showDisclosure = { asked += 1 }
        state.serveOnly()
        #expect(started() == ["fake:demo"])
        #expect(state.brainAccounts.isEmpty, "no key is read for it")
        #expect(state.session == nil && state.status == .off)
        // Another model picked meanwhile starts nothing and asks nothing.
        state.brainIsRunning = { true }
        state.chooseModel("Anthropic")
        #expect(state.provider == "Anthropic")
        #expect(started() == ["fake:demo"])
        #expect(state.session == nil && !state.needsDisclosure && asked == 0)
    }

    @Test func everythingElseAsksFirst() {
        let (state, started) = newPerson()
        var asked = 0
        state.showDisclosure = { asked += 1 }
        state.serveOnly()
        state.connect()
        #expect(asked == 1 && state.needsDisclosure && state.session == nil)
        #expect(started() == ["fake:demo"])
    }

    @Test func afterItTheServiceGetsWhatThePersonChose() {
        let (state, started) = newPerson()
        state.serveOnly()
        state.acceptDisclosure()
        #expect(started() == ["fake:demo"], "a yes alone starts nothing")
        state.serveOnly(false)
        state.connect()
        #expect(started() == ["fake:demo", "openai:gpt-6-luna"])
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
        base.speechKey = { "not-a-key" }
        let quiet = AppState.withoutCapture(base)
        #expect(!quiet.captureEnabled && quiet.blankFrames, "plain gray frames, and no Screen Recording")
        #expect(!quiet.inputTap && !quiet.flyToTargets && !quiet.speakLive)
        #expect(quiet.speech == nil && quiet.speechKey() == nil)
    }

    // MARK: The first minute on this computer

    @Test func itOnlyGoesLiveWhenTheEyesAreOverAndThePersonAgreed() {
        let (state, started) = newPerson()
        let world = FirstMinuteInApp(state: state)
        #expect(started() == ["fake:demo"] && state.servesOnly)
        #expect(world.sent == state.disclosureText && !world.facts.agreed)
        world.remember(.ears)
        #expect(started().count == 1, "nobody agreed yet")
        world.agree()
        #expect(world.facts.agreed)
        world.remember(.eyes)
        #expect(started().count == 1, "macOS may still close it")
        world.remember(.ears)
        #expect(started() == ["fake:demo", "openai:gpt-6-luna"] && !state.servesOnly)
        #expect(state.firstMinuteBeat == "ears")
        world.remember(nil)
        #expect(started().count == 2 && state.firstMinuteBeat == nil)
    }

    @Test func theSwitchOnTheLastCardSaysWhatIsSo() {
        final class LoginItems: LoginItemService {
            var state = LoginItemState.off, calls: [String] = []
            func register() throws { calls.append("on"); state = .on }
            func unregister() throws { calls.append("off"); state = .off }
        }
        let items = LoginItems(), (state, _) = newPerson(loginItem: LaunchAtLogin(service: items)), world = FirstMinuteInApp(state: state)
        #expect(!world.opensAtLogin)
        world.opensAtLogin = false
        #expect(items.calls.isEmpty, "it was off already")
        world.opensAtLogin = true
        #expect(items.calls == ["on"] && state.launchAtLoginEnabled && world.opensAtLogin)
        world.opensAtLogin = false
        #expect(items.calls == ["on", "off"] && !world.opensAtLogin)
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

    /// The service starts nobody for a kind of trigger it doesn't know (the kinds stand in `flow_dispatch.rs`), and one more for each
    /// name of somebody who is here.
    @Test func oneAIIsStartedAndNobodyElse() throws {
        let app = AIApp(try #require(HarnessCatalog.loadOrDefault().first)), ask = FirstMinuteInApp.toStart(app, in: "/tmp/hello", "Say hi to Ada.")
        #expect(ask["op"] as? String == "trigger" && ask["harness"] as? String == app.id && ask["text"] as? String == "Say hi to Ada.")
        #expect(ask["modality"] == nil && (ask["target_actors"] as? [String])?.count == 1)
    }

    @Test func theLineThatCallsAnAICanBeRunAsItIs() throws {
        final class Kept: PasteboardWriting {
            var text = ""
            func write(_ text: String) -> Bool { self.text = text; return true }
        }
        let (state, _) = newPerson(), kept = Kept()
        state.pasteboard = kept
        FirstMinuteInApp(state: state).copyTheCall()
        #expect(kept.text.hasSuffix("/Contents/MacOS/xdive-daemon say \"Hi\" --wait_s 60") && !kept.text.contains("{"), "\(kept.text)")
    }
}
