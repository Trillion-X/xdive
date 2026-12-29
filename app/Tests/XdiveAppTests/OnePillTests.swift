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
            state.isReplayedInput = { false }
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

        // Hide Priya's cursor -> notice waits quietly instead of opening a floating bar.
        cursors.settings.change(priya.key) { $0.show = CursorSettings.Show.none }
        stage.step(3.0)
        #expect(model.noticeCursorID == nil && !model.showsMiddleCard && model.cardRect == nil && model.quietNotices.count == 1)

        // Bring Priya's cursor back -> notice moves back onto Priya's cursor.
        cursors.settings.change(priya.key) { $0.show = nil }
        stage.step(0.4)
        #expect(model.noticeCursorID == stage.cursor(for: "priya")?.id && !model.showsMiddleCard)

        // Another app with no AI here -> by is nil, waits quietly with no floating bar.
        let external = #"{"mark":"m3","by":"An app on this Mac","parts":["live"],"places":{},"text":"An app on this Mac picked Gemini Live to talk with you live."}"#
        state.voiceStack.apply(try VoiceStackTests.snapshot(VoiceStackTests.answer(generation: 3, changedByOther: external)))
        stage.step(0.1)
        #expect(model.notice?.by == nil && model.noticeCursorID == nil && !model.showsMiddleCard && model.cardRect == nil && model.quietNotices.count == 1)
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
        await SpeechModelsTests.wait { model.notice == nil && model.noticeCursorID == nil }
        stage.step(1.0 / 60)
        #expect(answered.count == 1 && answered[0].0 == false && answered[0].1 == "m1")
        #expect(model.notice == nil && model.noticeCursorID == nil && !drew.hasNotice)
    }

    // MARK: - E: Quiet voice notices wait in the bell and Voice settings, never a floating bar

    private static func pressNoticeButton(_ title: String, in view: NSView?) throws {
        func find(_ element: Any?, depth: Int) -> NSObject? {
            guard let element = element as? NSObject, depth < 60 else { return nil }
            func ask(_ name: String) -> Any? {
                let question = NSSelectorFromString(name)
                return element.responds(to: question) ? element.perform(question)?.takeUnretainedValue() : nil
            }
            let names = [ask("accessibilityLabel"), ask("accessibilityTitle")].compactMap { $0 as? String }
            if names.contains(title), element.responds(to: NSSelectorFromString("accessibilityPerformPress")) {
                return element
            }
            for child in (ask("accessibilityChildren") as? [Any]) ?? [] {
                if let found = find(child, depth: depth + 1) { return found }
            }
            return nil
        }
        let control = try #require(find(view, depth: 0), "no button is called \(title) in \(labels(in: view))")
        _ = control.perform(NSSelectorFromString("accessibilityPerformPress"))
    }

    @Test func substituteVoiceWaitsOnlyInTheBellAndSettingsUntilItIsBack() throws {
        let stage = Stage()
        let state = stage.state, model = state.overlay.model
        state.actors[0].canonicalKey = "chat:1"
        state.actors[1].canonicalKey = "chat:2"
        var sounded = false
        state.onSoundCue = { _ in sounded = true }
        let first = try Envelope.decode(#"{"type":"voice.substitution","id":"evt_1","ts":1,"data":{"key":"chat:1","name":"Comet","active":true}}"#)
        state.session?.handle(first)
        state.session?.handle(first)
        state.session?.handle(try Envelope.decode(#"{"type":"voice.substitution","id":"evt_2","ts":2,"data":{"key":"chat:2","active":true}}"#))
        stage.step(0.1)
        #expect(!sounded && !state.answerIsProblem && model.bubble == nil)
        #expect(model.noticeCursorID == nil && !model.showsMiddleCard && model.cardRect == nil)
        #expect(model.quietNotices.map(\.text) == [
            "Comet's voice isn't here right now. You hear another one until it's back.",
            "One of your AIs' voices isn't here right now. You hear another one until it's back.",
        ])
        let notice = try #require(model.notice)
        #expect(notice.isQuiet && notice.button == "Pick another" && notice.close == "OK")
        state.session?.handle(try Envelope.decode(#"{"type":"voice.substitution","id":"evt_3","ts":3,"data":{"key":"chat:1","active":false}}"#))
        #expect(model.quietNotices.count == 1 && model.notice?.id != notice.id)
        state.actors.removeAll { $0.canonicalKey == "chat:2" }
        #expect(model.notices.isEmpty)
    }

    @Test func substituteVoiceButtonsWorkFromBothPlaces() async throws {
        let stage = Stage()
        let state = stage.state, model = state.overlay.model
        state.actors[0].canonicalKey = "chat:1"
        let service = try MadeUpService { _ in (200, VoiceStackTests.answer(generation: 1, changedByOther: "null")) }
        state.decisionsBaseURLOverride = service.url
        state.voiceStack.ownerConnection = { _ in (service.url, "owner-secret") }
        let settingsFile = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: settingsFile) }
        let feed = NoticeFeed()
        let list = hidden(PopoverView.NoticeList(center: feed.center, notices: model, onAction: { _, _, _ in }),
                          size: CGSize(width: 340, height: 240))
        let pane = hidden(SettingsVoicePane(state: state, capabilities: CapabilitiesSettingsStore(fileURL: settingsFile),
                                            store: state.voiceStack, models: SpeechModelsTests.models(#"echo "parakeet:v3:hearing 0""#),
                                            navigation: SettingsNavigationState(selectedPane: .voice)),
                          size: CGSize(width: 820, height: 1100))
        var picked: [String] = []
        state.onPickVoice = { picked.append($0) }
        let loss = try Envelope.decode(#"{"type":"voice.substitution","id":"evt_1","ts":1,"data":{"key":"chat:1","name":"Comet","active":true}}"#)
        try await withAScreenReader {
            state.session?.handle(loss)
            stage.now += 1
            let text = try #require(model.notice?.text)
            for window in [list, pane] {
                try await settle(window, 6)
                #expect(labels(in: window.contentView).contains(text))
            }
            try Self.pressNoticeButton("Pick another", in: list.contentView)
            #expect(picked == ["chat:1"] && model.notice?.text == text)
            try Self.pressNoticeButton("OK", in: pane.contentView)
            for window in [list, pane] {
                try await settle(window, 4)
                #expect(!labels(in: window.contentView).contains(text))
            }
            #expect(picked == ["chat:1"] && model.notice == nil)
        }

        state.session?.handle(loss)
        state.voices = [.init(id: "v1", label: "Low", engine: "one")]
        var saved: URLRequest?
        state.peerTransport = { request in
            saved = request
            return (Data(), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let delegate = AppDelegate(state: state)
        delegate.voiceChoices(for: "chat:1", current: nil).performActionForItem(at: 0)
        await SpeechModelsTests.wait { model.notice == nil }
        #expect(saved?.url?.path == "/api/peers/chat:1/identity" && model.notice == nil)
    }

    /// Nobody can answer: xDive's own sentence stands on the screen with the menu closed, and one press leads to where the person changes it.
    @Test func whenNobodyCanAnswerOnePressLeadsToWhereItCanBeChanged() async throws {
        let stage = Stage()
        let state = stage.state, model = state.overlay.model
        let stuck = "I heard you, but nobody is there to answer you yet.", place = "screen:xdive/pane-models"
        var opened: [SettingsView.Pane] = []
        state.openSettings = { opened.append($0) }
        func says(_ words: String, by who: String = AppState.ownAgentName, opens: String? = nil) async {
            var line: [String: Any] = ["id": UUID().uuidString, "mine": false, "actor_id": who, "speaker_id": who, "speaker_name": who,
                                       "text": words, "modality": "voice", "partial": false]
            line["opens"] = opens
            state.handleCoordinatorActivityEvent(type: "desk:event", payload: ["event": line])
            await Task { @MainActor in }.value
            stage.now += 1
        }
        await says(stuck, opens: place)
        await says(stuck, opens: place)
        #expect(model.notices.map(\.text) == [stuck] && model.showsMiddleCard, "one card, however often they ask")
        model.answerNotice(true, to: AppState.stuckNoticeID)
        #expect(opened == [.models] && model.notice == nil)

        await says(stuck, opens: place)
        await says("It's Tuesday.")
        #expect(model.notice == nil, "somebody answers again")

        let picked = { (who: String) in
            try VoiceStackTests.snapshot(VoiceStackTests.answer().replacingOccurrences(of: #""tts_voice": "af_heart","#, with: #""tts_voice": "af_heart", "thinks_with": {"pick": "\#(who)"},"#))
        }
        state.voiceStack.apply(try picked("one:a"))
        await says(stuck, opens: place)
        state.voiceStack.apply(try picked("one:a"))
        #expect(model.notice?.text == stuck, "nothing has changed")
        state.voiceStack.apply(try picked("two:b"))
        #expect(model.notice == nil, "they picked somebody else")

        await says("Look at your Settings.", by: "kai", opens: place)
        await says(stuck, opens: "screen:xdive/no-such-page")
        #expect(model.notice == nil && opened == [.models], "only xDive itself says so, and only with a page there is")
    }

    @Test func voiceChangeWithoutVisibleCursorWaitsQuietlyInTheBellWithItsCount() async throws {
        let stage = Stage()
        let state = stage.state, model = state.overlay.model, cursors = state.overlay.cursors
        #expect(stage.cursor(for: "kai") == nil)

        let change = #"{"mark":"m-quiet","by":"Kai","parts":["hears"],"places":{"hears":"on this Mac"},"text":"Kai picked Parakeet to hear you.","details":["Kai picked Parakeet to hear you."]}"#
        state.voiceStack.apply(try VoiceStackTests.snapshot(VoiceStackTests.answer(generation: 1, changedByOther: change)))
        stage.step(0.1)

        let notice = try #require(model.notice)
        #expect(notice.isQuiet && notice.mark == "m-quiet")
        #expect(model.noticeCursorID == nil && !model.showsMiddleCard && model.cardRect == nil && cursors.takesClicks == nil)

        // Even when the overlay renders, no middle card appears and cardRect stays nil.
        let overlayWindow = hidden(
            OverlayRootView(model: model, cursors: cursors, marks: state.overlay.marks, hand: state.overlay.hand,
                            hoverGlanceState: state.overlay.actorHoverGlance.state, displayID: model.cardDisplay,
                            origin: .zero, size: OnePillTests.screen.bounds.size, visibleFrame: OnePillTests.screen.free),
            size: OnePillTests.screen.bounds.size
        )
        try await settle(overlayWindow, 4)
        #expect(!model.showsMiddleCard && model.cardRect == nil && cursors.takesClicks == nil)

        // The bell counts the waiting change and its list shows it instead of the empty state.
        let feed = NoticeFeed()
        let bell = PopoverView.NoticeBellButton(center: feed.center, notices: model, isOpen: false) {}
        #expect(bell.unreadCount == 1)
        let bellWindow = hidden(bell, size: CGSize(width: 60, height: 40))
        let listWindow = hidden(
            PopoverView.NoticeList(center: feed.center, notices: model, onAction: { _, _, _ in }).frame(width: 340, height: 240),
            size: CGSize(width: 340, height: 240)
        )
        try await withAScreenReader {
            try await settle(bellWindow, 4)
            try await settle(listWindow, 4)
            #expect(labels(in: bellWindow.contentView).contains("Notifications, 1 unread"))
            let words = labels(in: listWindow.contentView)
            #expect(words.contains { $0.contains("Kai picked Parakeet to hear you.") }, "bell list must show quiet notice: \(words)")
            #expect(!words.contains("Questions and updates from your room appear here."))
        }
    }

    @Test func quietVoiceChangeStandsOnCursorWhenItComesAndReturnsToWaitingWhenItGoes() throws {
        let stage = Stage()
        let state = stage.state, model = state.overlay.model, cursors = state.overlay.cursors
        #expect(stage.cursor(for: "kai") == nil)

        let change = #"{"mark":"m-kai","by":"Kai","parts":["hears"],"places":{"hears":"on this Mac"},"text":"Kai picked Parakeet to hear you."}"#
        state.voiceStack.apply(try VoiceStackTests.snapshot(VoiceStackTests.answer(generation: 1, changedByOther: change)))
        stage.step(0.1)
        #expect(model.noticeCursorID == nil && !model.showsMiddleCard && model.cardRect == nil && cursors.takesClicks == nil)

        // Kai's cursor comes onto the screen -> the notice stands on Kai's card.
        cursors.hear([
            AIAtWork(id: "chat-drew", state: "working", kind: "code", say: "Working", since_ms: Date().timeIntervalSince1970 * 1000, windows: ["Editor"]),
            AIAtWork(id: "chat-priya", state: "working", kind: "test", say: "Testing", since_ms: Date().timeIntervalSince1970 * 1000, windows: ["Editor"]),
            AIAtWork(id: "chat-kai", state: "working", kind: "code", say: "Editing", since_ms: Date().timeIntervalSince1970 * 1000, windows: ["Editor"]),
        ], now: stage.now)
        stage.step(0.5)
        let kai = try #require(stage.cursor(for: "kai"))
        #expect(model.noticeCursorID == kai.id && kai.hasNotice && !model.showsMiddleCard && model.cardRect == nil)

        // Kai's cursor goes -> back to waiting quietly, never a floating bar.
        cursors.settings.change(kai.key) { $0.show = CursorSettings.Show.none }
        stage.step(3.0)
        #expect(model.noticeCursorID == nil && !kai.hasNotice && !model.showsMiddleCard && model.cardRect == nil && cursors.takesClicks == nil)
        #expect(model.quietNotices.map(\.mark) == ["m-kai"])
    }

    @Test func nonQuietNoticeGoesInFrontOfQuietOneWithoutMovingABusyAnswer() async throws {
        let stage = Stage(mode: .dryRun)
        let state = stage.state, model = state.overlay.model
        let drew = try #require(stage.cursor(for: "drew"))

        // Quiet voice change on Drew's cursor.
        let change = #"{"mark":"m-drew","by":"Drew","parts":["live"],"places":{"live":"on this Mac"},"text":"Drew picked AmphionLive 1.0 to talk with you live."}"#
        state.voiceStack.apply(try VoiceStackTests.snapshot(VoiceStackTests.answer(generation: 1, changedByOther: change)))
        stage.step(0.1)
        #expect(model.noticeCursorID == drew.id && !model.showsMiddleCard)

        // A non-quiet notice without a cursor arrives -> shown right away, quiet notice still waiting.
        state.modeHeld()
        stage.step(0.1)
        #expect(model.notice?.text == "Your AIs can't click or type right now." && model.notice?.isQuiet == false)
        #expect(model.showsMiddleCard && model.noticeCursorID == nil && !drew.hasNotice)
        #expect(model.quietNotices.map(\.mark) == ["m-drew"])

        // Answering the non-quiet notice returns the quiet one to Drew's cursor.
        stage.now += 1.0
        model.answerNotice(false)
        stage.step(0.1)
        #expect(model.notice?.mark == "m-drew" && model.noticeCursorID == drew.id && drew.hasNotice && !model.showsMiddleCard)

        // While a quiet notice is busy with an answer, a non-quiet notice must not move it away.
        model.clearNotice(id: AppState.voiceChangeNoticeID)
        let started = DispatchSemaphore(value: 0)
        let finish = DispatchSemaphore(value: 0)
        model.tell("Kai picked Parakeet to hear you.", id: "quiet-busy", mark: "m-busy", button: "Undo", close: "Keep", isQuiet: true) { _ in
            started.signal()
            await Task.detached { finish.wait() }.value
            return nil
        }
        stage.now += 1.0
        model.answerNotice(true, to: "quiet-busy", mark: "m-busy")
        await Task.detached { started.wait() }.value
        #expect(model.notice?.id == "quiet-busy" && model.notice?.busy == true)

        model.tell("Your AIs can't click or type right now.", id: "loud-next", button: "Let them") {}
        #expect(model.notice?.id == "quiet-busy", "busy notice must stay in front while answering")

        finish.signal()
        await SpeechModelsTests.wait { model.notice?.id == "loud-next" }
        #expect(model.notice?.id == "loud-next" && model.showsMiddleCard)
    }

    @Test func undoAndKeepFromBellAndVoiceSettingsAnswerOnceWithMarkAndClearEverywhere() async throws {
        let lock = NSLock()
        var recorded: [(takeBack: Bool, mark: String?)] = []
        var activeChange: String? = nil
        var generation = 1
        let service = try MadeUpService { request in
            if request.line == "POST /api/voice-stack/change" {
                let takeBack = request.body["take_back"] as? Bool ?? false
                let mark = request.body["mark"] as? String
                let nextGen: Int = lock.withLock {
                    recorded.append((takeBack, mark))
                    activeChange = nil
                    generation += 1
                    return generation
                }
                return (200, VoiceStackTests.answer(generation: nextGen, changedByOther: "null"))
            }
            let (gen, current) = lock.withLock { (generation, activeChange ?? "null") }
            return (200, VoiceStackTests.answer(generation: gen, changedByOther: current))
        }

        let stage = Stage()
        let state = stage.state, model = state.overlay.model
        state.decisionsBaseURLOverride = service.url
        state.voiceStack.ownerConnection = { _ in (service.url, "owner-secret") }

        let feed = NoticeFeed()
        let bell = PopoverView.NoticeBellButton(center: feed.center, notices: model, isOpen: false) {}
        let listWindow = hidden(
            PopoverView.NoticeList(center: feed.center, notices: model, onAction: { _, _, _ in }).frame(width: 340, height: 240),
            size: CGSize(width: 340, height: 240)
        )
        let settingsFile = FileManager.default.temporaryDirectory.appendingPathComponent("voice-quiet-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: settingsFile) }
        let models = SpeechModelsTests.models(#"echo "parakeet:v3:hearing 0""#)
        let voicePane = SettingsVoicePane(
            state: state,
            capabilities: CapabilitiesSettingsStore(fileURL: settingsFile),
            store: state.voiceStack,
            models: models,
            navigation: SettingsNavigationState(selectedPane: .voice)
        )
        let voiceWindow = hidden(voicePane, size: CGSize(width: 820, height: 1100))

        let cases: [(fromBell: Bool, button: String, takeBack: Bool, mark: String)] = [
            (true, "Undo", true, "m-bell-undo"),
            (true, "Keep", false, "m-bell-keep"),
            (false, "Undo", true, "m-voice-undo"),
            (false, "Keep", false, "m-voice-keep"),
        ]

        try await withAScreenReader {
            for (index, item) in cases.enumerated() {
                let text = "Kai picked Parakeet to hear you (\(item.mark))."
                let change = #"{"mark":"\#(item.mark)","by":"Kai","parts":["hears"],"places":{"hears":"on this Mac"},"text":"\#(text)"}"#
                let nextGen: Int = lock.withLock {
                    activeChange = change
                    generation += 1
                    return generation
                }
                state.voiceStack.apply(try VoiceStackTests.snapshot(VoiceStackTests.answer(generation: nextGen, changedByOther: change)))
                stage.step(0.1)
                try await settle(listWindow, 6)
                try await settle(voiceWindow, 6)

                #expect(bell.unreadCount == 1)
                #expect(labels(in: listWindow.contentView).contains(text))
                #expect(labels(in: voiceWindow.contentView).contains(text))

                // Settle window still protects presses from both new places.
                let targetView = item.fromBell ? listWindow.contentView : voiceWindow.contentView
                try Self.pressNoticeButton(item.button, in: targetView)
                #expect(lock.withLock { recorded.count } == index && model.notice?.mark == item.mark)

                // After settle time, pressing sends the answer once with the right mark and clears everywhere.
                stage.now += 1.0
                try Self.pressNoticeButton(item.button, in: targetView)
                await SpeechModelsTests.wait { model.quietNotices.isEmpty }
                try await settle(listWindow, 4)
                try await settle(voiceWindow, 4)

                let all = lock.withLock { recorded }
                #expect(all.count == index + 1)
                #expect(all.last?.takeBack == item.takeBack && all.last?.mark == item.mark)
                #expect(model.notice == nil && model.quietNotices.isEmpty && bell.unreadCount == 0)
                #expect(!labels(in: listWindow.contentView).contains(text))
                #expect(!labels(in: voiceWindow.contentView).contains(text))
                #expect(labels(in: listWindow.contentView).contains("Questions and updates from your room appear here."))
            }
        }
    }

    @Test func failedQuietNoticeAnswerShowsProblemLineAndStaysInBothPlaces() async throws {
        let change = #"{"mark":"m-fail","by":"Kai","parts":["hears"],"places":{"hears":"on this Mac"},"text":"Kai picked Parakeet to hear you."}"#
        let service = try MadeUpService { request in
            if request.line == "POST /api/voice-stack/change" {
                return (500, #"{"ok":false,"error":"disk full"}"#)
            }
            return (200, VoiceStackTests.answer(generation: 1, changedByOther: change))
        }

        let stage = Stage()
        let state = stage.state, model = state.overlay.model
        state.decisionsBaseURLOverride = service.url
        state.voiceStack.ownerConnection = { _ in (service.url, "owner-secret") }
        state.voiceStack.apply(try VoiceStackTests.snapshot(VoiceStackTests.answer(generation: 1, changedByOther: change)))
        stage.step(0.1)

        let feed = NoticeFeed()
        let listWindow = hidden(
            PopoverView.NoticeList(center: feed.center, notices: model, onAction: { _, _, _ in }).frame(width: 340, height: 240),
            size: CGSize(width: 340, height: 240)
        )
        let settingsFile = FileManager.default.temporaryDirectory.appendingPathComponent("voice-quiet-fail-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: settingsFile) }
        let models = SpeechModelsTests.models(#"echo "parakeet:v3:hearing 0""#)
        let voicePane = SettingsVoicePane(
            state: state,
            capabilities: CapabilitiesSettingsStore(fileURL: settingsFile),
            store: state.voiceStack,
            models: models,
            navigation: SettingsNavigationState(selectedPane: .voice)
        )
        let voiceWindow = hidden(voicePane, size: CGSize(width: 820, height: 1100))

        try await withAScreenReader {
            try await settle(listWindow, 6)
            try await settle(voiceWindow, 6)
            stage.now += 1.0
            try Self.pressNoticeButton("Undo", in: listWindow.contentView)
            await SpeechModelsTests.wait { model.notice?.problem != nil && model.notice?.busy == false }
            try await settle(listWindow, 6)
            try await settle(voiceWindow, 6)

            #expect(model.notice?.problem == "Couldn't undo it. Try again.")
            #expect(model.quietNotices.count == 1 && !model.showsMiddleCard && model.cardRect == nil)
            #expect(labels(in: listWindow.contentView).contains("Couldn't undo it. Try again."))
            #expect(labels(in: voiceWindow.contentView).contains("Couldn't undo it. Try again."))
            #expect(labels(in: listWindow.contentView).contains("Kai picked Parakeet to hear you."))
            #expect(labels(in: voiceWindow.contentView).contains("Kai picked Parakeet to hear you."))
        }
    }
}
