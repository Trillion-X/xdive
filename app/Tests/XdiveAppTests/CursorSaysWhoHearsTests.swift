import AppKit
import Foundation
import ScreenLookMacChrome
import SwiftUI
import Testing
@testable import XdiveApp
@testable import XdiveClient
@testable import XdiveCore

/// Proves all five requirements for "one piece with two places: the cursor says who hears you"
/// using made-up actors (Ada, Kai, Juno, Mira West) and zero real windows or sound.
@MainActor @Suite(.serialized) struct CursorSaysWhoHearsTests {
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
    private static let look = MacLook.current.rows(CursorLook.self)

    private final class Stage {
        let state: AppState
        let mic = StubMic()
        var now = 1000.0
        var pointer = CGPoint(x: 40, y: 860)
        var pressed = false
        private let store: UserDefaults
        private let suite = "ai.xdive.test.cursor-hears.\(UUID().uuidString)"

        @MainActor init() {
            _ = NSApplication.shared
            store = UserDefaults(suiteName: suite)!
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
            state.talkModes = [TalkMode(id: "hold", name: "Hold to talk", starts: [.keyDown], stops: [.keyUp])]
            state.actors = [
                ActorSeen(id: "ada", name: "Ada", voice: nil, working_on: "Editing code", speaking: false, provider: "anthropic", on_call: true, lifecycle: "active", sessionId: "chat-ada", atWork: true),
                ActorSeen(id: "kai", name: "Kai", voice: nil, working_on: nil, speaking: false, provider: "openai", on_call: true, lifecycle: "active", sessionId: "chat-kai"),
                ActorSeen(id: "juno", name: "Juno", voice: nil, working_on: nil, speaking: false, provider: "gemini", on_call: true, lifecycle: "active", sessionId: "chat-juno"),
            ]
            let session = ClientSession(config: SessionConfig(), overlay: state.overlay)
            state.session = session
            state.wire(session)
            session.events.connected(SessionCreated(session: UUID().uuidString))
            session.handle(Envelope(type: EventType.micState, ts: 0, data: ["state": .string("open"), "how": .string("session.create")]))
            state.overlay.cursors.untouched = { 0 }
            state.overlay.cursors.saw(CursorDesk(screens: [CursorSaysWhoHearsTests.screen], windows: [.init(id: 1, pid: 10, owner: "Editor", frame: CursorSaysWhoHearsTests.windowFrame)]), now: now)
            state.overlay.cursors.know(state.actors, connected: [])
            state.overlay.cursors.hear([AIAtWork(id: "chat-ada", state: "working", kind: "code", say: "Editing code", since_ms: Date().timeIntervalSince1970 * 1000, windows: ["Editor"])], now: now)
            state.aiList.know(state.actors)
            state.aiList.hears(["ai:ada"])
            state.talk(with: ["ada"])
            state.showWhoHears()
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

        @MainActor var adaCursor: LiveCursor? {
            state.overlay.cursors.shown.first { state.overlay.cursors.goes($0, by: "ada") }
        }

        @MainActor func userSays(_ text: String, speaker: String = "Mira West", final: Bool = true) {
            state.activeSpeakerName = speaker
            state.activeSpeakerId = "human:mira"
            state.session?.handle(Envelope(type: EventType.liveTranscript, ts: now, data: [
                "role": "user", "text": .string(text), "partial": .bool(!final), "final": .bool(final),
                "speaker": ["name": .string(speaker), "sure": .bool(true), "checked": .bool(true)],
            ]))
        }

        @MainActor func deliver(ok: Bool, targets: [String] = ["ada"], error: String? = nil, text: String = "Check the build") {
            state.handleCoordinatorActivityEvent(type: "room:message_delivered", payload: [
                "text": text, "modality": "voice", "targets": targets, "target_count": targets.count,
                "delivered": ok, "error": error as Any? ?? NSNull(),
            ])
        }
    }

    /// Point 1: When whoever hears them has a visible cursor, everything stands at that cursor's name and there is no pill.
    @Test func point1_visibleListenerCursorShowsEverythingAndHidesPill() throws {
        let stage = Stage()
        let state = stage.state, model = state.overlay.model, cursors = state.overlay.cursors
        let ada = try #require(stage.adaCursor)

        #expect(ada.here && ada.isHearing && ada.open)
        #expect(model.hearsCursorIDs == [ada.id])
        #expect(!model.showsHearsPill && !model.showsPill, "no floating pill while the hearing cursor is visible")
        #expect(model.hears?.onCursor == "Hears you")

        // Moving voice level drives the shared audio meter on the cursor.
        model.micLevel = 0.62
        #expect(model.audioMeter.level > 0.5)

        // Who spoke stands at the cursor via the shared `spoken` model.
        stage.userSays("Check the build")
        #expect(model.spoken?.name == "Mira" && model.spoken?.words == "Check the build")

        // Who missed a turn stands at the cursor via `next-dec27`'s existing voice-gate rejection path.
        state.session?.handle(Envelope(type: EventType.voiceGateRejected, ts: stage.now, data: [
            "turn_id": 1, "who": ["name": .null, "known": false], "words": "Background talk",
        ]))
        #expect(model.spoken?.name == "Somebody else" && model.spoken?.missed == "Ada didn't get it.")
        #expect(!model.showsPill, "still on the cursor, never a second pill")

        // Stop on the cursor's name closes the microphone in one click (no dwell required).
        ada.cardSize = CGSize(width: HearingBar.cursorWidth, height: 30)
        let stopRect = try #require(ada.hearsActionFrame)
        stage.pointer = CGPoint(x: stopRect.midX, y: stopRect.midY)
        stage.step(1.0 / 60)
        #expect(cursors.takesClicks?.contains(stage.pointer) == true)
        cursors.press()
        #expect(!state.live && !stage.mic.isOpen)

        // When the microphone closes while Ada is chosen, Talk again stands at Ada's cursor and reopens it.
        state.talk(with: ["ada"])
        state.session?.handle(Envelope(type: EventType.liveState, ts: stage.now, data: ["on": false, "reason": "quiet"]))
        state.showWhoHears()
        stage.step(0.2)
        #expect(model.hears?.isOpen == false && model.hears?.who == ["ada"])
        #expect(model.hearsCursorIDs == [ada.id] && !model.showsPill)
        let talkRect = try #require(ada.hearsActionFrame)
        stage.pointer = CGPoint(x: talkRect.midX, y: talkRect.midY)
        stage.step(1.0 / 60)
        cursors.press()
        #expect(state.live && stage.mic.isOpen)
    }

    /// Point 2: Problems fall back to the pill when no cursor can carry them; several hearers (up to 3) ride on their own cursors, and drawing keeps the pill.
    @Test func point2_fallbackToPillWhenNoSingleListenerCursorCanBeSeen() throws {
        let stage = Stage()
        let state = stage.state, model = state.overlay.model, cursors = state.overlay.cursors
        let ada = try #require(stage.adaCursor)
        #expect(model.hearsCursorIDs == [ada.id] && !model.showsHearsPill)

        // (a) Hidden individually -> no bar while open, falls back to pill when not answering.
        cursors.settings.change(ada.key) { $0.show = CursorSettings.Show.none }
        stage.step(3.0)
        #expect(model.hearsCursorIDs.isEmpty && !model.showsHearsPill && !model.showsPill)
        state.actors[0].canHear = false
        state.showWhoHears()
        #expect(model.hearsCursorIDs.isEmpty && model.showsHearsPill && model.showsPill)
        state.actors[0].canHear = true
        state.showWhoHears()
        cursors.settings.change(ada.key) { $0.show = nil }
        stage.step(0.4)
        #expect(model.hearsCursorIDs == [stage.adaCursor?.id].compactMap { $0 } && !model.showsHearsPill)

        // (b) On another desktop (occluded screen or stepped back) -> no bar while open, falls back to pill on a problem.
        cursors.isScreenVisible = { _ in false }
        state.overlay.syncHearsPlace()
        #expect(model.hearsCursorIDs.isEmpty && !model.showsHearsPill && !model.showsPill)
        state.actors[0].canHear = false
        state.showWhoHears()
        #expect(model.hearsCursorIDs.isEmpty && model.showsHearsPill && model.showsPill)
        state.actors[0].canHear = true
        state.showWhoHears()
        cursors.isScreenVisible = nil
        cursors.away = Self.screen.bounds
        state.overlay.syncHearsPlace()
        #expect(model.hearsCursorIDs.isEmpty && !model.showsHearsPill && !model.showsPill)
        cursors.away = nil
        stage.step(0.2)
        #expect(model.hearsCursorIDs == [stage.adaCursor?.id].compactMap { $0 } && !model.showsHearsPill)

        // (c) Several hear them (up to 3) -> each visible cursor carries the wave, no bar.
        state.aiList.hears(["ai:ada", "ai:kai"])
        state.showWhoHears()
        stage.step(0.5)
        let kai = try #require(cursors.shown.first { cursors.goes($0, by: "kai") })
        #expect(Set(model.hearsCursorIDs) == Set([stage.adaCursor?.id, kai.id].compactMap { $0 }) && !model.showsHearsPill && model.hears?.words == "Ada and Kai hear you")
        state.aiList.hears(["ai:ada"])
        state.showWhoHears()
        stage.step(0.2)
        #expect(model.hearsCursorIDs == [stage.adaCursor?.id].compactMap { $0 } && !model.showsHearsPill)

        // (d) The room hears them -> no bar; Ada's cursor still shows the wave when she hears too.
        state.isHeardInRoom = true
        state.showWhoHears()
        stage.step(0.2)
        #expect(model.hearsCursorIDs == [stage.adaCursor?.id].compactMap { $0 } && !model.showsHearsPill && model.hears?.words == "The room hears you. Ada hears you")
        state.isHeardInRoom = false
        state.showWhoHears()
        stage.step(0.2)
        #expect(model.hearsCursorIDs == [stage.adaCursor?.id].compactMap { $0 } && !model.showsHearsPill)

        // (e) Drawing -> falls back to pill so Stop/Talk stays clickable above the drawing bar.
        state.overlay.screenLayer.setInteractive(true)
        state.showWhoHears()
        stage.step(0.2)
        #expect(model.hearsCursorIDs.isEmpty && model.showsHearsPill && model.showsPill)
        state.overlay.screenLayer.setInteractive(false)
        state.showWhoHears()
        stage.step(0.2)
        #expect(model.hearsCursorIDs == [stage.adaCursor?.id].compactMap { $0 } && !model.showsHearsPill)
    }

    /// Point 3: "Hears you" stands only while words reach that AI; busy or unanswered is shown within 5 seconds using the existing missed-turn path.
    @Test func point3_hearsYouIsTrueAtEveryMomentAndReportsBusyOrNoAnswerWithinFiveSeconds() async throws {
        let stage = Stage()
        let state = stage.state, model = state.overlay.model
        #expect(state.hearsAnswerTimeout == .seconds(5))
        state.hearsAnswerTimeout = .milliseconds(60)
        #expect(model.hears?.reach == .open && model.hears?.onCursor == "Hears you")

        // Delivery fails because Ada's program is busy / can't wake -> immediately says Busy and records missed turn.
        stage.userSays("Check the build")
        stage.deliver(ok: false, error: "Ada didn't get this yet: xDive can't wake it. It hears it the next time it listens.")
        #expect(model.hears?.reach == .busy && model.hears?.onCursor == "Busy" && model.hears?.words == "Ada is busy")
        #expect(model.spoken?.missed?.contains("Ada didn't get this yet") == true)

        // Delivery succeeds -> back to "Hears you".
        stage.deliver(ok: true)
        #expect(model.hears?.reach == .open && model.hears?.onCursor == "Hears you")

        // Unanswered turn while Ada is working -> after timeout (<= 5 s) reports Busy and missed turn.
        stage.userSays("Run the linter")
        await SpeechModelsTests.wait { model.hears?.reach == .busy }
        #expect(model.hears?.reach == .busy && model.hears?.onCursor == "Busy")
        #expect(model.spoken?.missed == "Ada is busy and didn't get it.")

        // Recovery + unanswered turn while Ada is idle -> reports Not answering.
        stage.deliver(ok: true)
        state.actors[0].atWork = false
        state.actors[0].activity = nil
        stage.userSays("Are you there?")
        await SpeechModelsTests.wait { model.hears?.reach == .noAnswer }
        #expect(model.hears?.reach == .noAnswer && model.hears?.onCursor == "Not answering")
        #expect(model.spoken?.missed == "Ada didn't answer.")

        // Service reports `can_hear == false` (not resting) -> never falsely claims "Hears you".
        stage.deliver(ok: true)
        state.actors[0].canHear = false
        state.showWhoHears()
        #expect(model.hears?.reach == .noAnswer && model.hears?.onCursor == "Not answering")
        state.actors[0].canHear = true
        state.showWhoHears()
        #expect(model.hears?.reach == .open && model.hears?.onCursor == "Hears you")

        // Service unreachable -> never claims "Hears you".
        state.status = .unreachable("Connection lost")
        state.showWhoHears()
        #expect(model.hears?.reach == .noAnswer && model.hears?.onCursor == "Not answering")
    }

    /// The first click on an AI opens the microphone, and what turns sound into words may still be loading. The cursor says so until somebody hears them.
    @Test func theCursorSaysThatItGetsReady() {
        let stage = Stage()
        let state = stage.state, model = state.overlay.model
        #expect(model.hears?.onCursor == "Hears you")
        func isReady(_ ready: Bool) {
            state.handleRawSessionEnvelope(Envelope(type: "audio.mode.updated", ts: 0, data: ["mode": .string("turn_talk"), "ready": .bool(ready)]))
            state.showWhoHears()
        }
        isReady(false)
        #expect(model.hears?.who == ["ada"] && model.hears?.reach == .soon && model.hears?.onCursor == "Getting ready…")
        #expect(model.hearsCursorIDs == [stage.adaCursor?.id].compactMap { $0 } && !model.showsHearsPill)
        isReady(true)
        #expect(model.hears?.reach == .open && model.hears?.onCursor == "Hears you")
        let later = BuddyModel.Hears(who: ["ada"], words: "To hear you, xdive needs Wi-Fi once. Or type…", reach: .later)
        #expect(later.isOpen && later.onCursor == "Can't hear you yet")
    }

    @Test func whatXdiveTookCareOfItselfIsNoMissedSentence() async throws {
        let stage = Stage()
        let state = stage.state, model = state.overlay.model
        state.hearsAnswerTimeout = .milliseconds(60)
        for done in ["coordinator:done", "coordinator:silent_ack"] {
            stage.userSays("Quiet mode")
            state.handleCoordinatorActivityEvent(type: done, payload: [:])
            try await Task.sleep(for: .milliseconds(120))
            #expect(model.hears?.reach == .open && model.spoken?.missed == nil, "\(done)")
        }
    }

    @Test func troubleEndsWithTheMicrophone() async throws {
        let stage = Stage()
        let state = stage.state, model = state.overlay.model
        stage.userSays("Check the build")
        stage.deliver(ok: false, error: "xDive can't wake it.")
        #expect(model.hears?.reach == .busy)
        state.setMicMuted(true)
        state.showWhoHears()
        state.setMicMuted(false)
        state.showWhoHears()
        #expect(model.hears?.reach == .open)
    }

    /// What stands on the cursor, read off the picture: it changes with the model although the cursor stays the same.
    @Test func theCursorShowsWhatIsTrueNow() async throws {
        let stage = Stage()
        let model = stage.state.overlay.model, cursors = stage.state.overlay.cursors
        let ada = try #require(cursors.all.first { model.hearsCursorIDs.contains($0.id) }), screen = try #require(ada.screen)
        let host = NSHostingView(rootView: LiveCursorsView(cursors: cursors, talk: ActorHoverGlanceState(), model: model, screen: screen))
        host.frame = CGRect(origin: .zero, size: screen.size)
        let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        try await withAScreenReader {
            @MainActor func said() async throws -> String {
                try await Task.sleep(for: .milliseconds(200))
                host.layoutSubtreeIfNeeded()
                return labels(in: host).joined(separator: " | ")
            }
            let open = try await said()
            #expect(open.contains("Hears you"), "\(open)")
            stage.state.setMicMuted(true)
            stage.state.showWhoHears()
            let closed = try await said()
            #expect(!closed.contains("Hears you"), "\(closed)")
        }
    }

    /// Point 4: Name + activity + hearing status fit on one line, nothing jumps when words change, and all four edges stay on screen.
    @Test func point4_nameAndActivityFitOneLineWithoutJumpingAndStayReadableAtAllFourEdges() throws {
        let stage = Stage()
        let state = stage.state, model = state.overlay.model, cursors = state.overlay.cursors
        let ada = try #require(stage.adaCursor)

        // Single-line stability: changing activity words or reach status never changes width or height.
        var widths: Set<Int> = [], heights: Set<Int> = []
        for work in ["", "Working", "Editing code", "Running the whole integration test suite across modules"] {
            cursors.hear([AIAtWork(id: "chat-ada", state: "working", kind: "code", say: work, since_ms: Date().timeIntervalSince1970 * 1000, windows: ["Editor"])], now: stage.now)
            stage.step(1.5)
            for reach in [BuddyModel.Hears.Reach.open, .busy, .noAnswer, .closed] {
                model.hears = .init(who: ["ada"], words: "Ada", reach: reach)
                state.overlay.syncHearsPlace()
                let card = LiveCursorFigure(cursor: ada, model: model, hears: model.hears, spoken: model.spoken)
                    .environment(\.macLook, MacLook.current)
                    .environment(\.livingAvatarStatic, true)
                let host = NSHostingController(rootView: card)
                host.view.layoutSubtreeIfNeeded()
                let measured = NSHostingController(rootView:
                    CursorCard(name: ada.name, word: ada.displayedWord, open: true, faceWidth: 26, onLeft: false, fixedWidth: HearingBar.cursorWidth,
                               trailing: AnyView(HearingBar(hears: model.hears!, meter: model.audioMeter, onCursor: true, onStop: {}, onTalk: {}))) {
                        Color.clear.frame(width: 22, height: 22)
                    }.environment(\.macLook, MacLook.current)
                ).sizeThatFits(in: CGSize(width: 600, height: 120))
                widths.insert(Int(measured.width.rounded()))
                heights.insert(Int(measured.height.rounded()))
            }
        }
        #expect(widths == [Int(HearingBar.cursorWidth)], "card width never jumps when words or reach change: \(widths)")
        #expect(heights.count == 1 && (heights.first ?? 99) <= 32, "fits on one line with constant height: \(heights)")

        // All four edges + corners stay strictly inside screen bounds (both single-line and tall with missed-turn speech).
        model.hears = .init(who: ["ada"], words: "Ada hears you")
        state.overlay.syncHearsPlace()
        for cardHeight in [30.0, 96.0] {
            ada.cardSize = CGSize(width: HearingBar.cursorWidth, height: cardHeight)
            for spot in [
                CGPoint(x: 720, y: 450),   // middle
                CGPoint(x: 720, y: 32),    // top edge
                CGPoint(x: 720, y: 882),   // bottom edge
                CGPoint(x: 16, y: 450),    // left edge
                CGPoint(x: 1412, y: 450),  // right edge
                CGPoint(x: 1412, y: 882),  // bottom-right corner
                CGPoint(x: 16, y: 882),    // bottom-left corner
            ] {
                cursors.settings.change(ada.key) { $0.place = spot }
                stage.step(0.6)
                ada.staysOnTheScreen(Self.look)
                let frame = ada.cardFrame(Self.look)
                #expect(Self.screen.bounds.insetBy(dx: 7.5, dy: 7.5).contains(frame),
                        "card \(frame) escaped screen \(Self.screen.bounds) at tip \(spot) (h=\(cardHeight))")
            }
        }
    }

    /// Before, "Getting ready…" cut "Running tests" to "Runnin…" beside a gap: the word got only half of the room that was left.
    @Test func whatTheAIDoesIsOnlyCutWhenTheCardIsFull() throws {
        let stage = Stage()
        let meter = stage.state.overlay.model.audioMeter
        // The card with as much room taken as `width` says, and nothing drawn there: what is left to compare are the name and the word.
        func picture(_ work: String?, beside width: CGFloat, name: String = "Ada") throws -> Data {
            let host = NSHostingView(rootView:
                CursorCard(name: name, word: work, open: true, faceWidth: 26, onLeft: false, fixedWidth: HearingBar.cursorWidth,
                           trailing: AnyView(Color.clear.frame(width: width, height: 1))) {
                    Color.clear.frame(width: 22, height: 22)
                }.environment(\.macLook, MacLook.current)
            )
            host.appearance = NSAppearance(named: .aqua)
            host.frame = CGRect(origin: .zero, size: host.fittingSize)
            host.layoutSubtreeIfNeeded()
            #expect(host.fittingSize.width == HearingBar.cursorWidth)
            let image = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: image)
            return try #require(image.tiffRepresentation)
        }
        for reach in [BuddyModel.Hears.Reach.soon, .open] {
            let bar = NSHostingController(rootView:
                HearingBar(hears: .init(who: ["ada"], words: "Ada", reach: reach), meter: meter, onCursor: true, onStop: {}, onTalk: {})
            ).sizeThatFits(in: CGSize(width: 600, height: 120)).width
            #expect(try picture("Running tests", beside: bar) == picture("Running tests", beside: 1), "cut beside empty room: \(reach)")
            let long = "Running the whole integration test suite across modules"
            #expect(try picture(long, beside: bar) != picture(long, beside: 1), "the pictures show whether a word is cut")
            // Too little room for even its beginning: the word isn't there, instead of "Runni…".
            #expect(try picture("Running tests", beside: HearingBar.cursorWidth - 150, name: "Sadie") == picture(nil, beside: 1, name: "Sadie"))
        }
    }

    /// Point 5 + Visual Proof: no new settings or modes, and renders real-view PNGs across all states, edges, and light/dark.
    @Test func point5_noNewSettingsAndRenderProofPictures() throws {
        #expect(InputMode.allCases.count == 4)
        let stage = Stage()
        let state = stage.state, model = state.overlay.model, cursors = state.overlay.cursors
        let ada = try #require(stage.adaCursor)
        model.audioMeter.update(level: 0.68, bands: [0.24, 0.48, 0.72, 0.90, 0.82, 0.64, 0.86, 0.78, 0.56, 0.42, 0.30, 0.20])

        let outDir = ProcessInfo.processInfo.environment["CURSOR_HEARS_PROOF"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        if let outDir { try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true) }

        func snap(_ name: String, width: CGFloat = 520, height: CGFloat = 200, @ViewBuilder content: () -> some View) throws {
            for scheme in [ColorScheme.light, .dark] {
                let ground = LinearGradient(
                    colors: scheme == .dark
                        ? [Color(red: 0.11, green: 0.13, blue: 0.17), Color(red: 0.18, green: 0.19, blue: 0.23)]
                        : [Color(red: 0.82, green: 0.87, blue: 0.93), Color(red: 0.93, green: 0.91, blue: 0.87)],
                    startPoint: .topLeading, endPoint: .bottomTrailing
                )
                let view = ZStack(alignment: .topLeading) {
                    ground
                    content()
                }
                .frame(width: width, height: height)
                .environment(\.colorScheme, scheme)
                .environment(\.macLook, MacLook.current)
                .environment(\.livingAvatarStatic, true)
                let host = NSHostingView(rootView: view)
                let appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
                host.appearance = appearance
                host.frame = NSRect(x: 0, y: 0, width: width, height: height)
                host.layoutSubtreeIfNeeded()
                let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                if let appearance {
                    appearance.performAsCurrentDrawingAppearance { host.cacheDisplay(in: host.bounds, to: rep) }
                } else {
                    host.cacheDisplay(in: host.bounds, to: rep)
                }
                #expect(rep.pixelsWide > 100 && rep.pixelsHigh > 100)
                if let outDir {
                    try rep.representation(using: .png, properties: [:])?
                        .write(to: outDir.appendingPathComponent("\(name)-\(scheme == .dark ? "dark" : "light").png"))
                }
            }
        }

        // Helper to render the real OverlayRootView in a compact viewport so both cursor and absence/presence of pill are proven directly.
        func overlayScene(_ name: String, size: CGSize = CGSize(width: 560, height: 220), tip: CGPoint,
                          reach: BuddyModel.Hears.Reach = .open, spoken: BuddyModel.Speech? = nil, hidden: Bool = false) throws {
            let bounds = CGRect(origin: .zero, size: size)
            let localScreen = CursorDesk.Screen(bounds: bounds, free: bounds)
            cursors.saw(CursorDesk(screens: [localScreen], windows: [.init(id: 1, pid: 10, owner: "Editor", frame: bounds)]), now: stage.now)
            cursors.settings.change(ada.key) {
                $0.show = hidden ? CursorSettings.Show.none : nil
                $0.place = tip
            }
            model.hears = .init(who: ["ada"], words: reach == .busy ? "Ada is busy" : reach == .noAnswer ? "Ada isn't answering" : reach == .closed ? "Nobody hears you" : "Ada hears you", reach: reach)
            model.spoken = spoken
            stage.step(hidden ? 3.0 : 1.5)
            if let cur = stage.adaCursor {
                cur.cardSize = CGSize(width: HearingBar.cursorWidth, height: spoken == nil ? 30 : 88)
                cur.staysOnTheScreen(Self.look)
            }
            state.overlay.syncHearsPlace()
            try snap(name, width: size.width, height: size.height) {
                OverlayRootView(model: model, cursors: cursors, hand: state.overlay.hand,
                                hoverGlanceState: state.overlay.actorHoverGlance.state, displayID: model.hearsDisplay,
                                origin: .zero, size: size, visibleFrame: bounds)
            }
        }

        try overlayScene("middle-hearing", tip: CGPoint(x: 90, y: 78))
        try overlayScene("edge-top", tip: CGPoint(x: 90, y: 8))
        try overlayScene("edge-bottom", tip: CGPoint(x: 90, y: 196))
        try overlayScene("edge-left", tip: CGPoint(x: 8, y: 86))
        try overlayScene("edge-right", tip: CGPoint(x: 536, y: 86))
        try overlayScene("busy", tip: CGPoint(x: 90, y: 78), reach: .busy)
        try overlayScene("no-answer", tip: CGPoint(x: 90, y: 78), reach: .noAnswer)
        try overlayScene("missed", size: CGSize(width: 560, height: 240), tip: CGPoint(x: 90, y: 48),
                         spoken: .init(keptOut: "Can you open the spreadsheet from Tuesday?", from: "Ada"))
        try overlayScene("talk-again", tip: CGPoint(x: 90, y: 78), reach: .closed)
        try overlayScene("hidden-pill", tip: CGPoint(x: 90, y: 78), reach: .noAnswer, hidden: true)
    }
}
