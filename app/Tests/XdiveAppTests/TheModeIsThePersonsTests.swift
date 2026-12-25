import Foundation
import Testing
@testable import XdiveApp
@testable import XdiveClient
@testable import XdiveCore

/// Preview and Guide promise that nothing is clicked, and "One app" that nothing else is seen. Only the person ends them.
@Suite(.serialized) @MainActor struct TheModeIsThePersonsTests {
    private func heard(_ json: String) throws -> Envelope { try Envelope.decode(json) }
    private func change(to mode: String) throws -> Envelope {
        try heard(#"{"type":"session.configure","id":"evt_1","ts":1,"data":{"mode":"\#(mode)"}}"#)
    }

    @Test func aMessageNeverEndsPreviewOrGuide() throws {
        for held in [InputMode.dryRun, .guide] {
            let session = self.session(held)
            for wanted in ["background", "drive"] {
                session.handle(try change(to: wanted))
                #expect(session.config.mode == held && session.executor.mode == held, "\(held) became \(wanted)")
                #expect(session.executor.poster is RecordingPoster)
                #expect(session.backend(for: WireCommand(cmdID: "c1", line: "press return", frameSeq: nil, mode: wanted)) == nil)
            }
        }
        // What the person lets AIs do, an AI may narrow and widen again.
        let session = self.session(.background)
        for mode in ["dry-run", "background", "guide", "background"] {
            session.handle(try change(to: mode))
            #expect(session.config.mode.rawValue == mode)
        }
    }

    @Test func aMessageNeverShowsMoreThanTheOneAppThePersonPicked() throws {
        func ask(_ session: ClientSession, _ data: String) throws { session.handle(try heard(#"{"type":"session.configure","id":"evt_1","ts":1,"data":\#(data)}"#)) }
        for picked in ["Notes", nil] {
            let session = self.session(.background, .app, picked)
            var sent = [Envelope]()
            session.connection.sentTap = { sent.append($0) }
            for more in [#"{"clear_target_app":true,"capture_mode":"screen"}"#, #"{"target_app":"Mail","capture_mode":"app"}"#, #"{"target_app":"Notes","capture_mode":"screen"}"#,
                         #"{"capture_mode":"screen"}"#, #"{"surface":"virtual_display","actor_id":"a","place_app_on_virtual":"Mail"}"#, #"{"detach_virtual":true,"actor_id":"a"}"#] {
                try ask(session, more)
                #expect(session.config.captureMode == .app && session.config.targetApp == picked && session.executor.targetApp == picked, "\(more)")
                let capture = session.configCapture()
                #expect(capture.mode == .app && capture.targetApp == picked, "\(more)")
            }
            #expect(sent.first { $0.type == EventType.sessionSurface }?.data["error"]?.string == "only_one_app")
        }
        // Of the whole screen an AI may look at one app only, and go back.
        let session = self.session(.background)
        for (wanted, app) in [(#"{"target_app":"Mail","capture_mode":"app"}"#, "Mail"), (#"{"target_app":"Notes","capture_mode":"app"}"#, "Notes"), (#"{"clear_target_app":true}"#, nil)] {
            try ask(session, wanted)
            #expect(session.config.targetApp == app && session.config.captureMode == (app == nil ? .screen : .app))
        }
    }

    @Test func whatThePersonPicksInSettingsBeginsAtOnce() {
        let (state, starts) = app(.background)
        state.consent.accept(state.shownRecipients)
        (state.privateApp, state.captureMode) = ("Notes", .app)
        for change in [{ state.captureMode = .screen }, { state.captureMode = .app }, { state.privateApp = "Mail" }] {
            state.session = session(.background, .app, "Notes")
            let before = starts()
            change()
            #expect(starts() == before + 1)
        }
    }

    private func session(_ mode: InputMode, _ capture: CaptureMode = .screen, _ app: String? = nil) -> ClientSession {
        var config = SessionConfig()
        config.mode = mode
        config.driveConsent = true
        (config.captureMode, config.targetApp, config.captureEnabled) = (capture, app, false)
        return ClientSession(config: config)
    }

    private func app(_ mode: InputMode) -> (AppState, () -> Int) {
        KeychainStore.service = "ai.xdive.the-mode-tests"  // never the real keys
        let suite = "ai.xdive.app.the-mode-tests", store = UserDefaults(suiteName: suite)!  // never the real settings
        store.removePersistentDomain(forName: suite)
        let state = AppState(store: store)
        state.keyIsSaved = { _ in false }
        state.chatgptSignIn = .chatgpt  // no `codex` process in tests
        state.mode = mode
        state.brainURL = "ws://127.0.0.1:8765/v1/session"
        state.autoStartBrain = true
        var starts = 0
        state.ensureBrain = { _, _ in starts += 1 }  // never answers: no real brain
        state.overlay.model.injectedReason = { nil }
        return (state, { starts })
    }

    @Test func thePersonHearsItOnceAndTheirPressLetsAIsWorkAgain() throws {
        let (state, starts) = app(.dryRun)
        state.consent.accept(state.shownRecipients)
        let session = self.session(.dryRun)
        state.session = session
        state.wire(session)
        session.handle(try heard(#"{"type":"mode.held","id":"evt_1","ts":1,"data":{"mode":"dry-run"}}"#))
        let model = state.overlay.model, notice = try #require(model.notice)
        #expect(notice.button == "Keep mouse")
        model.answerNotice(true)
        #expect(model.notice != nil && state.mode == .dryRun, "a press that was already on its way counts for nothing")
        model.clock = { BuddyModel.now + 1 }
        model.injectedReason = { "xdive was posting input" }
        model.answerNotice(true)
        #expect(model.notice != nil && state.mode == .dryRun, "nothing xDive posts can press it")
        model.injectedReason = { nil }
        let before = starts()
        model.answerNotice(true)
        #expect(model.notice == nil && state.mode == .background)
        #expect(starts() == before + 1, "connected AIs get the new session without another press")
    }

    @Test func afterNotNowItDoesNotComeBackUntilAnotherModeWasPicked() {
        let (state, _) = app(.guide)
        state.modeHeld()
        #expect(state.overlay.model.notice != nil)
        state.overlay.model.answerNotice(false)
        #expect(state.mode == .guide)
        for _ in 0..<3 { state.modeHeld() }
        #expect(state.overlay.model.notice == nil)
        state.mode = .background
        state.modeHeld()
        #expect(state.overlay.model.notice == nil, "nothing is held back now")
        state.mode = .guide
        state.modeHeld()
        #expect(state.overlay.model.notice != nil)
        state.mode = .background  // picked in Settings instead
        #expect(state.overlay.model.notice == nil)
    }

    @Test func theNoticeTakesItsClicksWithTheOrbOff() {
        let there = CGRect(x: 500, y: 700, width: 300, height: 36)
        for (at, takes) in [(CGPoint(x: 600, y: 715), true), (CGPoint(x: 600, y: 600), false)] {
            #expect(OverlayController.shouldCaptureMouseEvents(pointer: at, visible: false, pillRect: nil, card: there, isDraggingPill: false) == takes)
        }
    }

    @Test func settingsSaysWhyOnlyInPreview() {
        #expect(SettingsGeneralPane.whyNothingIsClicked(in: .dryRun)?.contains("Choose Keep mouse") == true)
        for mode in [InputMode.background, .guide, .drive] { #expect(SettingsGeneralPane.whyNothingIsClicked(in: mode) == nil) }
    }

    /// Its old "Preview replay" button sent an old task to every AI again, and left Preview on for good.
    @Test func nothingInHistoryStartsATaskOrChangesTheMode() throws {
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let history = try String(contentsOf: app.appendingPathComponent("Sources/XdiveApp/HistoryView.swift"), encoding: .utf8)
        for start in ["state.ask(", "sendText(", "steerPeers(", "state.mode", "replay"] { #expect(!history.contains(start), "\(start)") }
    }

    /// With no key, no plan and no local model xDive picks the Demo model itself. Settings showed "Keep mouse", and the session got Preview.
    @Test func aNewcomerWithTheDemoModelGetsTheModeSettingsShows() {
        let (state, _) = app(.background)
        state.useDemoModel()
        for mode in [InputMode.background, .guide, .dryRun] {
            state.mode = mode
            #expect(state.effectiveMode == mode)
        }
        #expect(state.confirmRisky, "risky steps still ask")
    }

    @Test func theDemoAndTheFirstLookStillOnlyPlan() {
        for start in [{ (s: AppState) in s.runDemo() }, { $0.runInstantDemo() }, { $0.runFirstLook() }] {
            let (state, _) = app(.background)
            state.useDemoModel()
            state.consent = Disclosure.Consent()
            start(state)
            #expect(state.effectiveMode == .dryRun && state.mode == .background)
        }
    }

    /// Who had 2 saved, when it was how long a question flashed up, gets the 20 seconds too.
    @Test func aQuestionStandsTwentySecondsWhateverWasSavedBefore() {
        let suite = "ai.xdive.app.the-seconds-tests", store = UserDefaults(suiteName: suite)!
        store.removePersistentDomain(forName: suite)
        defer { store.removePersistentDomain(forName: suite) }
        store.set(2, forKey: "countdown")
        let state = AppState(store: store)
        #expect(state.countdown == 20 && store.object(forKey: "countdown") == nil)
        #expect(ClientSession.confirmWait(requested: 45, limit: Double(state.countdown)) == 20)
        state.countdown = 30
        #expect(AppState(store: store).countdown == 30)
    }
}
