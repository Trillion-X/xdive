import AVFoundation
import ScreenLookMacChrome
import AppKit
import Combine
import Testing
import XdiveCore
@testable import XdiveClient

/// In 7647efb a card opened by a click on an AI's cursor stayed on the screen for good.
@Suite(.serialized) @MainActor struct CardOpenedByAClickTests {
    private final class Mouse { var at = CGPoint(x: 400, y: 400) }

    private func agent(_ name: String, speaking: Bool = false) -> ActorSeen {
        ActorSeen(id: "agent:\(name)", name: name, voice: nil, working_on: nil, speaking: speaking)
    }

    private func open(writing: Bool, _ mouse: Mouse) -> ActorHoverGlanceController {
        let glance = ActorHoverGlanceController(dismissGraceMs: 200, captureSnapshot: { _, _ in nil })
        glance.ordersPanelFront = false
        glance.pointer = { mouse.at }
        glance.presentImmediately(actor: agent("Ada"), anchorRect: nil, expandMessage: writing, openPanelWindow: false)
        return glance
    }

    private func closes(_ glance: ActorHoverGlanceController, within seconds: Double) async -> Bool {
        for _ in 0..<Int(seconds * 20) where glance.isPresented { try? await Task.sleep(for: .milliseconds(50)) }
        return !glance.isPresented
    }

    @Test func itClosesOnceYourPointerLeft() async {
        let mouse = Mouse(), glance = open(writing: false, mouse)
        #expect(await !closes(glance, within: 0.8), "it stays while your pointer is where you clicked")
        mouse.at = CGPoint(x: 1200, y: 40)
        #expect(await closes(glance, within: 10))
    }

    @Test func anEmptyMessageBoxDoesNotHoldItOpen() async {
        let mouse = Mouse(), glance = open(writing: true, mouse)
        mouse.at = CGPoint(x: 1200, y: 40)
        #expect(await closes(glance, within: 10))
    }

    @Test func itStaysWhileYouWriteAndKeepsWhatYouWrote() async {
        ActorHoverGlanceCard.drafts["agent:Ada"] = "Please also"
        defer { ActorHoverGlanceCard.drafts = [:] }
        let mouse = Mouse(), glance = open(writing: true, mouse)
        mouse.at = CGPoint(x: 1200, y: 40)
        #expect(await !closes(glance, within: 1.5), "you may write with your pointer anywhere")
        glance.clicked(in: nil)
        #expect(!glance.isPresented)
        #expect(ActorHoverGlanceCard.drafts["agent:Ada"] == "Please also")
    }

    @Test func itStaysWhileYouSayAMessageAndClosingItStopsTheMicrophone() async {
        var stops = 0
        ActorHoverGlanceCard.drafts["agent:Ada"] = "Please"
        ActorHoverGlanceCard.hearing = ("agent:Ada", { stops += 1; return "call me" })
        defer { ActorHoverGlanceCard.drafts = [:]; ActorHoverGlanceCard.hearing = nil }
        let mouse = Mouse(), glance = open(writing: true, mouse)
        mouse.at = CGPoint(x: 1200, y: 40)
        #expect(await !closes(glance, within: 1.5))
        glance.pressed(key: 53)
        #expect(!glance.isPresented && stops == 1)
        #expect(ActorHoverGlanceCard.drafts["agent:Ada"] == "Please call me")
    }

    /// Hidden together with xdive, nothing would show that it hears them.
    @Test func aCardNobodyCanSeeStopsTheMicrophone() throws {
        var stops = 0
        defer { ActorHoverGlanceCard.drafts = [:]; ActorHoverGlanceCard.hearing = nil }
        let glance = ActorHoverGlanceController(dismissGraceMs: 200, captureSnapshot: { _, _ in nil })
        glance.ordersPanelFront = false
        glance.presentImmediately(actor: agent("Ada"), anchorRect: CGRect(x: 300, y: 300, width: 20, height: 20), expandMessage: true)
        defer { glance.dismissImmediately() }
        let card = try #require(glance.window)
        var isSeen = true
        glance.isSeen = { _ in isSeen }
        func goesUnseen(_ window: NSWindow) { NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window) }
        ActorHoverGlanceCard.hearing = ("agent:Ada", { stops += 1; return "call me" })
        isSeen = false
        goesUnseen(NSWindow())
        #expect(glance.isPresented && stops == 0, "that was another window")
        goesUnseen(card)
        #expect(!glance.isPresented && stops == 1)
        #expect(ActorHoverGlanceCard.drafts["agent:Ada"] == "call me", "what they said is kept")
    }

    /// The microphone opens a moment after the press, or after macOS asked. By then the card may be hidden.
    @Test func aMicrophoneThatOpensForAHiddenCardClosesAtOnce() {
        var stops = 0
        defer { ActorHoverGlanceCard.drafts = [:]; ActorHoverGlanceCard.hearing = nil }
        let glance = ActorHoverGlanceController(dismissGraceMs: 200, captureSnapshot: { _, _ in nil })
        glance.ordersPanelFront = false
        glance.isSeen = { _ in false }
        glance.presentImmediately(actor: agent("Ada"), anchorRect: CGRect(x: 300, y: 300, width: 20, height: 20), expandMessage: true)
        defer { glance.dismissImmediately() }
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: glance.window)
        #expect(glance.isPresented, "it hears nobody yet")
        ActorHoverGlanceCard.hearing = ("agent:Ada", { stops += 1; return "" })
        #expect(!glance.isPresented && stops == 1 && ActorHoverGlanceCard.hearing == nil)
    }

    /// The card can stay open when the microphone closes, as behind a locked screen. Then its box has the words.
    @Test func anOpenCardGetsWhatWasSaid() {
        defer { ActorHoverGlanceCard.drafts = [:]; ActorHoverGlanceCard.hearing = nil }
        var told: [String] = []
        let watch = ActorHoverGlanceCard.kept.sink { told.append($0) }
        defer { watch.cancel() }
        ActorHoverGlanceCard.hearing = ("agent:Kept", { "call me" })
        ActorHoverGlanceCard.stopHearing()
        #expect(told.contains("agent:Kept") && ActorHoverGlanceCard.drafts["agent:Kept"] == "call me")
    }

    /// macOS may ask first. Whoever closes the box meanwhile is not heard when they say yes.
    @Test func dictatingThatEndedBeforeItBeganOpensNoMicrophone() async throws {
        let (asks, lent) = (LosslessVoiceDictationController.asksMac, LosslessVoiceDictationController.lentInput)
        defer { LosslessVoiceDictationController.asksMac = asks; LosslessVoiceDictationController.lentInput = lent }
        var answer: (@MainActor @Sendable (String?) -> Void)?, opened = 0, closed = 0
        LosslessVoiceDictationController.asksMac = { answer = $0 }
        LosslessVoiceDictationController.lentInput = DictationInput { _, _ in opened += 1; return { closed += 1 } }
        var dictation: LosslessVoiceDictationController? = LosslessVoiceDictationController()
        dictation?.start()
        #expect(dictation?.finishAndCommit() == "")
        answer?(nil)
        #expect(opened == 0 && dictation?.isListening == false)
        dictation?.start()
        answer?(nil)
        try #require(opened == 1, "speech recognition isn't there on this Mac")
        dictation = nil
        #expect(closed == 1, "nobody is left who could close it")
    }

    @Test func escapeClosesItAndOtherKeysDoNot() {
        let glance = open(writing: true, Mouse())
        glance.pressed(key: 0)
        #expect(glance.isPresented)
        glance.pressed(key: 53)
        #expect(!glance.isPresented)
    }

    @Test func aClickInItsOwnListOrFileChooserLeavesItOpen() {
        let glance = open(writing: false, Mouse())
        glance.state.openInPresented = true
        glance.clicked(in: NSWindow())
        #expect(glance.isPresented)
        glance.state.openInPresented = false
        glance.clicked(in: NSWindow())
        #expect(!glance.isPresented)
    }

    @Test func scrollingTheListClosesItUnlessYouHaveBegunSomethingInIt() {
        let writing = open(writing: true, Mouse())
        writing.scrolled(in: NSWindow())
        #expect(writing.isPresented)
        let glance = open(writing: false, Mouse())
        glance.scrolled(in: NSWindow())
        #expect(!glance.isPresented)
    }

    @Test func anOpenCardIsDrawnAgainOnlyWhenSomethingChanged() {
        let glance = open(writing: false, Mouse())
        glance.keepUp(level: 0.1, connected: ["Ada"])
        var draws = 0
        let watching = glance.state.objectWillChange.sink { draws += 1 }
        for frame in 0..<60 { glance.keepUp(level: Double(frame) / 60, connected: ["Ada"]) }
        #expect(draws == 0, "Ada says nothing, so your microphone changes nothing on the card")
        glance.keepUp(level: 0, connected: ["Ada", "Bo"])
        #expect(draws == 1)
        glance.state.actor = agent("Ada", speaking: true)
        glance.keepUp(level: 0.5, connected: ["Ada", "Bo"])
        #expect(glance.state.speechLevel == 0.5)
        watching.cancel()
    }
}
