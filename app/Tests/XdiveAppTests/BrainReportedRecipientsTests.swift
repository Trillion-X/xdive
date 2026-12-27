import Foundation
import Testing
@testable import XdiveApp
@testable import XdiveClient
@testable import XdiveCore

/// The service says who gets something with the models picked now. The app closes the session before anything goes to somebody the
/// person has not accepted, and asks with their name.
@MainActor
struct BrainReportedRecipientsTests {
    /// The app with consent for `accepted`, and a session that reports `goesTo`.
    func connected(_ goesTo: Disclosure.GoesTo?, accepted: Set<String> = []) -> (AppState, ClientSession, () -> Int) {
        let state = onboardingState()
        state.consent = Disclosure.Consent(accepted: accepted)
        #expect(state.recipients.isEmpty && state.disclosureAccepted)
        var disclosed = 0
        state.showDisclosure = { disclosed += 1 }
        state.pendingText = ["open Notes"]
        let s = ClientSession(config: SessionConfig())
        state.session = s
        state.status = .connecting
        state.wire(s)
        s.events.connected(SessionCreated(session: "s", goes_to: goesTo, voice_local: true))
        return (state, s, { disclosed })
    }

    @Test func disclosureSaysVoiceStaysLocalOnlyWhenTheBrainReportsIt() {
        let state = onboardingState()
        for report in [true, false, nil] as [Bool?] {
            state.brainReportsVoiceLocal = report
            #expect(state.voiceStaysLocal == (report == true))
        }
        let (connectedState, _, _) = connected([:], accepted: ["Google"])
        connectedState.hear(goesTo: ["voice": "Google"])
        #expect(!connectedState.voiceStaysLocal)
        connectedState.hear(goesTo: [:])
        #expect(connectedState.voiceStaysLocal)
    }

    @Test func somebodyNewIsNamedBeforeAnythingIsSent() {
        let (state, _, disclosed) = connected(["words": "Anthropic"])
        #expect(state.recipients == ["Anthropic"] && state.disclosureText.contains("goes to Anthropic"))
        #expect(!state.disclosureAccepted && state.needsDisclosure && disclosed() == 1)
        #expect(state.session == nil && state.status == .off)
        #expect(state.pendingText == ["open Notes"])  // not sent; waits for the answer
        #expect(state.disclosureNewLine == "New since you last agreed: Anthropic.")
    }

    @Test func theCompanyThatSpeaksIsNamedBeforeAnythingIsSent() {
        let (state, _, disclosed) = connected(["speech": "OpenAI"])
        #expect(state.recipients == ["OpenAI"] && state.disclosureText.contains("goes to OpenAI"))
        #expect(state.session == nil && state.needsDisclosure && disclosed() == 1)
        #expect(state.pendingText == ["open Notes"])
    }

    @Test func somebodyAcceptedIsNotAskedForAgain() {
        let (state, s, disclosed) = connected(["words": "Anthropic", "pictures": "Anthropic"], accepted: ["Anthropic"])
        #expect(state.recipients == ["Anthropic"] && disclosed() == 0)
        #expect(state.status == .connected && state.session === s)
        #expect(state.pendingText.isEmpty)  // sent
    }

    /// Everything here, or a service from before it could say.
    @Test func nobodyGetsAnything() {
        for goesTo in [[:], nil] as [Disclosure.GoesTo?] {
            let (state, s, disclosed) = connected(goesTo)
            #expect(state.recipients.isEmpty && disclosed() == 0)
            #expect(state.status == .connected && state.session === s)
        }
    }
}
