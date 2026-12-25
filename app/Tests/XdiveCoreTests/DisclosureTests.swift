import Foundation
import Testing
@testable import XdiveCore

@Suite struct DisclosureTests {
    /// The person agrees to these words, so they say where what an AI sees goes, and nothing that isn't so.
    @Test func whatStaysHereAndWhatGoesWhereIsSaid() {
        let ais = "An AI sees your screen only when it looks, and what it sees goes to the company behind it."
        func text(_ goesTo: Disclosure.GoesTo) -> String { Disclosure.text(capture: .screen, targetApp: nil, goesTo: goesTo) }
        #expect(text([:]) == "\(ais) Your voice stays on this Mac.")
        #expect(text(["words": "Anthropic"]) == "\(ais) What you say to xdive goes to Anthropic as text. Your voice stays on this Mac.")
        #expect(text(["pictures": "your server at studio.local"])
            == "\(ais) Pictures of your screen go to your server at studio.local when an AI has xdive check something. Your voice stays on this Mac.")
        #expect(text(["speech": "OpenAI"]) == "\(ais) What xdive says goes to OpenAI as text, for its voice. Your voice stays on this Mac.")
        #expect(text(["voice": "Google"]) == "\(ais) Your voice goes to Google while you talk live.")
    }

    @Test func oneSharedAppIsNamed() {
        #expect(Disclosure.text(capture: .app, targetApp: "Safari", goesTo: [:])
            == "An AI sees only Safari, and only when it looks. What it sees goes to the company behind it. Your voice stays on this Mac.")
        #expect(Disclosure.text(capture: .app, targetApp: nil, goesTo: [:]).hasPrefix("Pick the app that AIs may see."))
    }

    @Test func somebodyNewIsAskedForOnce() {
        var consent = Disclosure.Consent()
        #expect(!consent.covers([]))  // the first run always asks
        consent.accept([])
        #expect(consent.covers([]) && !consent.covers(["Google"]))
        #expect(Disclosure.newRecipientsLine(consent.unaccepted(["Google", "OpenAI"])) == "New since you last agreed: Google and OpenAI.")
        consent.accept(["Google"])
        #expect(consent.unaccepted(["Google", "OpenAI"]) == ["OpenAI"])
        consent.accept(["OpenAI"])
        #expect(consent.covers(["Google"]) && consent.stored == ["Google", "OpenAI"])  // back to Google: nothing to ask
        #expect(Disclosure.newRecipientsLine([]) == nil)
    }

    /// Stored as the accepted set. An install that accepted the old plain flag agreed that nothing of its own is sent.
    @Test func consentLoadsTheSetOrMigratesTheOldFlag() {
        #expect(Disclosure.Consent.load(stored: ["OpenAI"], legacyAccepted: true).stored == ["OpenAI"])
        #expect(Disclosure.Consent.load(stored: nil, legacyAccepted: true).stored == [])
        #expect(Disclosure.Consent.load(stored: nil, legacyAccepted: false).accepted == nil)
    }

    @Test func sessionCreateCarriesCaptureAndConfirmations() throws {
        let d = DisplayInfo(id: 1, widthPt: 100, heightPt: 100, scale: 2, originX: 0, originY: 0)
        let screen = try JSONSerialization.jsonObject(with: JSONEncoder().encode(
            SessionCreate(displays: [d], mode: .background, inputBackend: "ax+pid"))) as? [String: Any]
        #expect(screen?["capture"] as? String == "screen")
        #expect(screen?["confirmations"] == nil)  // default on: not sent
        let priv = try JSONSerialization.jsonObject(with: JSONEncoder().encode(
            SessionCreate(displays: [d], mode: .background, inputBackend: "ax+pid", targetApp: "FixtureApp",
                          capture: .app, confirmations: false))) as? [String: Any]
        #expect(priv?["capture"] as? String == "app")
        #expect(priv?["confirmations"] as? Bool == false)
    }
}
