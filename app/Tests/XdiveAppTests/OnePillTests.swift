import AppKit
import Foundation
import ScreenLookMacChrome
import SwiftUI
import Testing
@testable import XdiveApp
@testable import XdiveClient
@testable import XdiveCore

/// One place to look: notices and hearing live on the cursor card, non-problem bars go away,
/// the stop square becomes "Stop", and hit areas keep buttons clickable and the rest click-through.
@MainActor @Suite(.serialized) struct OnePillTests {
    private final class StubMic: MicrophoneStreaming {
        var onChunk: ((Data) -> Void)?
        var onLevel: ((Double) -> Void)?
        var deviceID: UInt32?
        var isOpen = false
        func start() throws { isOpen = true }
        func stop() { isOpen = false }
    }

    private static let screen = CursorDesk.Screen(
        bounds: CGRect(x: 0, y: 0, width: 1440, height: 900),
        free: CGRect(x: 0, y: 25, width: 1440, height: 875)
    )
    private static let windowFrame = CGRect(x: 120, y: 120, width: 760, height: 560)

    private final class Stage {
        let state: AppState
        let mic = StubMic()
        var now = 1000.0
        var pointer = CGPoint(x: 40, y: 860)
        var pressed = false
        private let store: UserDefaults
        private let suite = "ai.xdive.test.one-pill.\(UUID().uuidString)"

        @MainActor init(mode: InputMode = .background) {
            _ = NSApplication.shared
            store = UserDefaults(suiteName: suite)!
            store.set(mode.rawValue, forKey: "mode")
            state = AppState(store: store, mic: mic)
            state.keyIsSaved = { _ in true }
            state.consent = Disclosure.Consent(accepted: Set(state.recipients))
            state.startAudioWatch = { _ in {} }
            state.decisionsTransport = { _ in throw URLError(.cannotConnectToHost) }
            state.controlSocketSend = { _, _, _ in ["ok": true] }
            state.readPermissions = { .init(screenRecording: true, accessibility: true, microphone: .allowed) }
            state.recordReadiness = { _ in }
            state.schedulePermissionCheck = { _ in }
            state.overlay.opensWindows = false
            state.pressedByAnAI = { false }
            state.onSoundCue = { _ in }
            state.overlay.model.clock = { [weak self] in self?.now ?? 1000.0 }
            state.overlay.model.injectedReason = { nil }
            state.talkModes = [TalkMode(id: "hold", name: "Hold to talk", starts: [.keyDown], stops: [.keyUp])]
            state.actors = [
                ActorSeen(id: "drew", name: "Drew", voice: nil, working_on: "Working", speaking: false, provider: "anthropic", on_call: true, lifecycle: "active", sessionId: "chat-drew", atWork: true),
                ActorSeen(id: "priya", name: "Priya", voice: nil, working_on: "Testing", speaking: false, provider: "openai", on_call: true, lifecycle: "active", sessionId: "chat-priya", atWork: true),
                ActorSeen(id: "kai", name: "Kai", voice: nil, working_on: nil, speaking: false, provider: "gemini", on_call: true, lifecycle: "active", sessionId: "chat-kai"),
                ActorSeen(id: "juno", name: "Juno", voice: nil, working_on: nil, speaking: false, provider: "anthropic", on_call: true, lifecycle: "active", sessionId: "chat-juno"),
            ]
            let session = ClientSession(config: SessionConfig(), overlay: state.overlay)
            state.session = session
            state.wire(session)
            session.events.connected(SessionCreated(session: UUID().uuidString))
            session.handle(Envelope(type: EventType.micState, ts: 0, data: ["state": .string("open"), "how": .string("session.create")]))
            state.overlay.cursors.untouched = { 0 }
            state.overlay.cursors.saw(CursorDesk(screens: [OnePillTests.screen], windows: [.init(id: 1, pid: 10, owner: "Editor", frame: OnePillTests.windowFrame)]), now: now)
            state.overlay.cursors.know(state.actors, connected: [])
            state.overlay.cursors.hear([
                AIAtWork(id: "chat-drew", state: "working", kind: "code", say: "Working", since_ms: Date().timeIntervalSince1970 * 1000, windows: ["Editor"]),
                AIAtWork(id: "chat-priya", state: "working", kind: "test", say: "Testing", since_ms: Date().timeIntervalSince1970 * 1000, windows: ["Editor"]),
            ], now: now)
            state.aiList.know(state.actors)
            step(1.0)
        }
        deinit { store.removePersistentDomain(forName: suite) }

        @MainActor func step(_ seconds: Double) {
            let end = now + seconds
            while now < end {
                now = min(end, now + 1.0 / 60)
                state.overlay.cursors.step(pointer: pointer, pressed: pressed, now: now)
                state.overlay.syncHearsPlace()
            }
        }

        @MainActor func cursor(for actorID: String) -> LiveCursor? {
            state.overlay.cursors.shown.first { state.overlay.cursors.goes($0, by: actorID) }
        }
    }

    // MARK: - A: Notice stands on the cursor of whoever caused it

    @Test func voiceNoticeStandsOnItsCursorsCardAndMovesWhenCursorComesOrGoes() throws {
        let stage = Stage()
        let state = stage.state, model = state.overlay.model, cursors = state.overlay.cursors
        let drew = try #require(stage.cursor(for: "drew"))
        let priya = try #require(stage.cursor(for: "priya"))

        // Single AI in change.by -> resolves to Drew, stands on Drew's cursor, not in the middle.
        let single = #"{"mark":"m1","by":"Drew","parts":["live"],"places":{"live":"on this Mac"},"text":"Drew picked AmphionLive 1.0 to talk with you live.","details":["Drew picked AmphionLive 1.0 to talk with you live."]}"#
        state.voiceStack.apply(try VoiceStackTests.snapshot(VoiceStackTests.answer(generation: 1, changedByOther: single)))
        stage.step(0.1)

        let notice = try #require(model.notice)
        #expect(notice.by == "drew")
        #expect(model.noticeCursorID == drew.id)
        #expect(drew.hasNotice && drew.open)
        #expect(!model.showsMiddleCard && model.cardRect == nil)
        #expect(notice.textOnCard(for: drew.name) == "Picked AmphionLive 1.0 to talk with you live.")
        #expect(notice.textOnCard(for: priya.name) == notice.text, "only strip when the text begins with that AI's name")

        // Multiple names in change.by -> resolves to the last one who changed something (Priya).
        let multi = #"{"mark":"m2","by":"Drew and Priya","parts":["live","hears"],"places":{},"text":"Drew and Priya changed how you and your AIs talk.","details":["Drew picked AmphionLive 1.0 to talk with you live.","Priya picked Parakeet to hear you."]}"#
        state.voiceStack.apply(try VoiceStackTests.snapshot(VoiceStackTests.answer(generation: 2, changedByOther: multi)))
        stage.step(0.1)

        let second = try #require(model.notice)
        #expect(second.by == "priya")
        #expect(model.noticeCursorID == priya.id && priya.hasNotice && !drew.hasNotice)
        #expect(second.textOnCard(for: priya.name) == "Drew and Priya changed how you and your AIs talk.")
        #expect(second.textOnCard(for: drew.name) == "Drew and Priya changed how you and your AIs talk.", "never turn 'Drew and Priya' into 'And Priya'")

        // Hide Priya's cursor -> notice moves to the middle so it is never lost.
        cursors.settings.change(priya.key) { $0.show = CursorSettings.Show.none }
        stage.step(3.0)
        #expect(model.noticeCursorID == nil && model.showsMiddleCard)

        // Bring Priya's cursor back -> notice moves back onto Priya's cursor.
        cursors.settings.change(priya.key) { $0.show = nil }
        stage.step(0.4)
        #expect(model.noticeCursorID == stage.cursor(for: "priya")?.id && !model.showsMiddleCard)

        // Another app with no AI here -> by is nil, stays in the middle.
        let external = #"{"mark":"m3","by":"An app on this Mac","parts":["live"],"places":{},"text":"An app on this Mac picked Gemini Live to talk with you live."}"#
        state.voiceStack.apply(try VoiceStackTests.snapshot(VoiceStackTests.answer(generation: 3, changedByOther: external)))
        stage.step(0.1)
        #expect(model.notice?.by == nil && model.noticeCursorID == nil && model.showsMiddleCard)
    }

    @Test func modeHeldUsesKnownActorAndConfirmComesBeforeNotice() throws {
        let stage = Stage(mode: .dryRun)
        let state = stage.state, model = state.overlay.model
        let drew = try #require(stage.cursor(for: "drew"))
        #expect(state.mode == .dryRun)

        state.session?.handle(try Envelope.decode(#"{"type":"mode.held","id":"evt_1","ts":1,"data":{"mode":"dry-run","by":"drew"}}"#))
        stage.step(0.1)

        let notice = try #require(model.notice)
        #expect(notice.by == "drew")
        #expect(notice.text == "Your AIs can't click or type right now.")
        #expect(notice.textOnCard(for: drew.name) == notice.text)
        #expect(model.noticeCursorID == drew.id && !model.showsMiddleCard)

        // A question (model.confirm) comes before a notice everywhere.
        model.requestConfirm(id: "c1", summary: "Press \"Send\"", countdown: 20, who: "Drew")
        stage.step(0.1)
        #expect(model.noticeCursorID == nil && !drew.hasNotice && model.showsMiddleCard)

        // Once the question is answered, the notice returns to Drew's cursor.
        stage.now += 1.0
        model.answerConfirm(false)
        stage.step(0.1)
        #expect(model.noticeCursorID == drew.id && drew.hasNotice && !model.showsMiddleCard)
    }

    // MARK: - B: Several hearers on cursors, non-problem bars go away, problems and pen stay

    @Test func upToThreeHearersShowWaveOnCursorsAndMoreThanThreeShowOnNone() throws {
        let stage = Stage()
        let state = stage.state, model = state.overlay.model, cursors = state.overlay.cursors

        // 2 hearers -> both cursors show the wave, no bar.
        state.aiList.hears(["ai:drew", "ai:priya"])
        state.talk(with: ["drew"])
        state.showWhoHears()
        stage.step(0.5)
        let drew = try #require(stage.cursor(for: "drew"))
        let priya = try #require(stage.cursor(for: "priya"))
        #expect(cursors.hear == ["drew", "priya"])
        #expect(Set(model.hearsCursorIDs) == Set([drew.id, priya.id]))
        #expect(drew.isHearing && priya.isHearing)
        #expect(!model.showsHearsPill && !model.showsPill)

        // 3 hearers -> all three cursors show the wave, no bar.
        state.aiList.hears(["ai:drew", "ai:priya", "ai:kai"])
        state.showWhoHears()
        stage.step(0.5)
        let kai = try #require(stage.cursor(for: "kai"))
        #expect(cursors.hear == ["drew", "priya", "kai"])
        #expect(Set(model.hearsCursorIDs) == Set([drew.id, priya.id, kai.id]))
        #expect(drew.isHearing && priya.isHearing && kai.isHearing)
        #expect(!model.showsHearsPill && !model.showsPill)

        // 4 hearers -> wave stands on none, no bar.
        state.aiList.hears(["ai:drew", "ai:priya", "ai:kai", "ai:juno"])
        state.showWhoHears()
        stage.step(0.5)
        #expect(cursors.hear.isEmpty && model.hearsCursorIDs.isEmpty)
        #expect(!drew.isHearing && !priya.isHearing && !kai.isHearing)
        #expect(!model.showsHearsPill && !model.showsPill)
    }

    @Test func nonProblemStatesHideBarWhileProblemsAndPenKeepIt() {
        let model = BuddyModel()
        model.visible = false

        // States that are not a problem never make a bar when not drawing.
        for hears in [
            BuddyModel.Hears(words: "Say a name"),
            BuddyModel.Hears(words: "xDive hears you"),
            BuddyModel.Hears(words: "One moment…"),
            BuddyModel.Hears(words: "The room hears you"),
            BuddyModel.Hears(who: ["drew", "priya"], words: "Drew and Priya hear you"),
            BuddyModel.Hears(who: ["drew"], words: "Drew hears you"),
        ] {
            model.hears = hears
            #expect(!model.showsHearsPill && !model.showsPill, "\(hears.words) must not show a bar")
        }

        // Real problems with no cursor carrying them stay at the pill's place.
        for problem in [
            BuddyModel.Hears(words: "Nobody hears you", isOpen: false),
            BuddyModel.Hears(who: ["drew"], words: "Drew isn't answering", reach: .noAnswer),
            BuddyModel.Hears(words: "Not answering", reach: .noAnswer),
        ] {
            model.hears = problem
            #expect(model.showsHearsPill && model.showsPill, "\(problem.words) must stay at the pill's place")
        }

        // While drawing with the pen, today's bar stays for all states.
        model.isPenOut = true
        model.hears = .init(words: "Say a name")
        #expect(model.showsHearsPill && model.showsPill)
    }

    // MARK: - C: Stop is the word "Stop", no unlabelled square

    @Test func stopButtonUsesTheWordStopWithNoStopGlyph() async throws {
        let buddyViews = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/XdiveClient/UI/BuddyViews.swift")
        let source = try String(contentsOf: buddyViews, encoding: .utf8)
        #expect(!source.contains("stopGlyph"), "unlabelled stop square must be removed")
        #expect(source.contains("Button(\"Stop\""), "stop button must carry the word Stop")

        let meter = AudioSignalMeter()
        let onCursorBar = HearingBar(hears: .init(who: ["drew"], words: "Drew hears you"), meter: meter, onCursor: true, onStop: {}, onTalk: {})
        let pillBar = HearingBar(hears: .init(words: "Not answering", reach: .noAnswer), meter: meter, onCursor: false, onStop: {}, onTalk: {})
        let labelPill = LabelPill(state: .working, text: "Working", onStop: {})

        for (view, says) in [(AnyView(onCursorBar), "Stop listening"), (AnyView(pillBar), "Not answering"), (AnyView(labelPill), "xdive, Working")] {
            let host = NSHostingView(rootView: view.environment(\.macLook, MacLook.current))
            host.frame = NSRect(x: 0, y: 0, width: 400, height: 60)
            let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            try await withAScreenReader {
                try await Task.sleep(for: .milliseconds(100))
                host.layoutSubtreeIfNeeded()
                let found = labels(in: host)
                #expect(found.contains(says), "a bar and a label are one thing for a screen reader: expected \(says) in \(found)")
            }
        }
    }

    // MARK: - D: Pointer and hit areas on a cursor card with a notice

    @Test func noticeButtonsOnCursorTakeClicksAndRestOfCardStaysClickThrough() async throws {
        let stage = Stage()
        let state = stage.state, model = state.overlay.model, cursors = state.overlay.cursors
        let drew = try #require(stage.cursor(for: "drew"))

        var answered: [(Bool, String?)] = []
        func tell(_ mark: String) {
            model.tell("Drew picked AmphionLive 1.0 to talk with you live.", details: ["Drew picked AmphionLive 1.0 to talk with you live."],
                       id: "voice", mark: mark, by: "drew", button: "Undo", close: "Keep") { pressed in
                answered.append((pressed, mark))
                return nil
            }
            stage.step(0.1)
            // The measured size and buttons of the card.
            drew.cardSize = CGSize(width: 264, height: 96)
            drew.noticeFramesInCard = LiveCursor.NoticeFrames(
                details: CGRect(x: 34, y: 34, width: 210, height: 22),
                close: CGRect(x: 34, y: 64, width: 52, height: 24),
                button: CGRect(x: 92, y: 64, width: 56, height: 24)
            )
        }
        func desk(_ controls: [CGRect] = []) -> CursorDesk {
            CursorDesk(screens: [OnePillTests.screen], windows: [.init(id: 1, pid: 10, owner: "Editor", frame: OnePillTests.windowFrame)], controls: controls)
        }
        tell("m0")
        #expect(model.noticeCursorID == drew.id && drew.hasNotice && model.cardRect == nil)

        // Rest of the card (outside buttons, over an underlying app control) lets clicks pass through.
        let card = drew.cardFrame(MacLook.current.rows())
        let nonButton = CGPoint(x: card.minX + 12, y: card.minY + 12)
        cursors.saw(desk([card]), now: stage.now)
        stage.pointer = nonButton
        stage.step(1.0 / 60)
        #expect(cursors.takesClicks == nil, "non-button area over an app control must stay click-through")
        #expect(!OverlayController.shouldCaptureMouseEvents(pointer: nonButton, visible: model.showsPill, pillRect: model.pillRect, cursor: cursors.takesClicks, card: model.cardRect, isDraggingPill: false))

        // The cursor makes room for that control. Then something new is told, and nothing of the app lies under the card.
        stage.pointer = CGPoint(x: 40, y: 860)
        cursors.saw(desk(), now: stage.now)
        stage.step(4)
        tell("m1")

        // Moving onto the details toggle captures clicks immediately and toggles details on press.
        let detailsRect = try #require(drew.noticeFrame(.details))
        let buttonRect = try #require(drew.noticeFrame(.button))
        stage.pointer = CGPoint(x: detailsRect.midX, y: detailsRect.midY)
        stage.step(1.0 / 60)
        #expect(cursors.takesClicks?.contains(stage.pointer) == true)
        #expect(!drew.noticeDetailsOpen)
        cursors.press()
        #expect(drew.noticeDetailsOpen)

        // Pressing Undo before settle time is refused, just like in NoticePill.
        stage.pointer = CGPoint(x: buttonRect.midX, y: buttonRect.midY)
        stage.step(1.0 / 60)
        #expect(cursors.takesClicks?.contains(stage.pointer) == true)
        cursors.press()
        #expect(answered.isEmpty && model.notice != nil, "settle window protects presses on the cursor card too")

        // While the pointer is on its card the cursor holds still, whatever its AI does.
        stage.now += 1.0
        let stood = drew.place.tip
        let beside = CGPoint(x: stood.x + 40, y: stood.y)
        cursors.pen("drew", at: beside, now: stage.now)
        for _ in 0..<3 { stage.step(1.0 / 60) }
        #expect(drew.place.tip == stood, "a cursor under the pointer holds still")

        // An AI moves its own cursor under the pointer: a button that has only just come there doesn't count.
        stage.pointer = CGPoint(x: 40, y: 860)
        for _ in 0..<30 { stage.step(1.0 / 60) }
        cursors.pen("drew", at: beside, now: stage.now)
        for _ in 0..<3 { stage.step(1.0 / 60) }
        #expect(stage.now - drew.movedAt < 0.1)
        stage.pointer = try #require(drew.noticeFrame(.button)).origin.applying(.init(translationX: 6, y: 6))
        stage.step(1.0 / 60)
        #expect(cursors.takesClicks?.contains(stage.pointer) == true)
        cursors.press()
        #expect(answered.isEmpty && model.notice?.busy == false)
        for _ in 0..<240 { stage.step(1.0 / 60) }

        // After settle time, pressing Keep sends false with the notice's mark and clears the notice.
        stage.now += 1.0
        let keep = try #require(drew.noticeFrame(.close))
        stage.pointer = CGPoint(x: keep.midX, y: keep.midY)
        stage.step(1.0 / 60)
        cursors.press()
        await SpeechModelsTests.wait { model.notice == nil }
        #expect(answered.count == 1 && answered[0].0 == false && answered[0].1 == "m1")
        #expect(model.noticeCursorID == nil && !drew.hasNotice)
    }
}
