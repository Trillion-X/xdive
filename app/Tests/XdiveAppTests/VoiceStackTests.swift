import Foundation
import Network
import SwiftUI
import Testing
@testable import XdiveApp
@testable import XdiveClient
@testable import XdiveCore

/// Settings > Voice: whoever is picked there hears and speaks, and nobody gets anything before the person has said yes.
@MainActor @Suite struct VoiceStackTests {
    /// What the service answers. `isHere`: Parakeet has been downloaded.
    nonisolated static func answer(generation: Int = 1, live: String = "here", hears: String = "mine", why: String? = nil, speaks: String = "kokoro-82m", kokoroLacks: String? = nil, isHere: Bool = true, goesTo: String = "{}", changedByOther: String = "null", forgottenKeys: String = "null") -> String {
        func words(_ text: String?) -> String { text.map { #""\#($0)""# } ?? "null" }
        return """
        {"ok": true,
         "generation": \(generation),
         "voice_engines": [{"id": "here", "label": "xdive on this Mac", "company": null, "missing": null}, {"id": "other-local", "label": "Other on this Mac", "company": null, "missing": null}, {"id": "gemini", "label": "Gemini Live", "company": "Google", "missing": null, "billing_tier": "paid"}],
         "stt_engines": [
           {"id": "whisper", "label": "Whisper", "company": "OpenAI", "missing": "Needs a key", "download": null, "is_own": false},
           {"id": "parakeet-tdt-0.6b-v3", "label": "Parakeet", "company": null, "missing": \(isHere ? "null" : #""Isn't on this Mac yet""#),
            "download": \(isHere ? "null" : #"{"model": "parakeet:v3", "gives": "hearing", "bytes": 697000000}"#), "is_own": false},
           {"id": "mine", "label": "Studio Mac", "company": null, "missing": null, "download": null, "is_own": true, "default_base_url": "http://127.0.0.1:8178/v1"},
           {"id": "scribe", "label": "Scribe", "company": "ElevenLabs", "missing": null, "download": null, "is_own": false}],
         "tts_engines": [
           {"id": "kokoro-82m", "label": "Kokoro", "company": null, "missing": \(words(kokoroLacks)), "download": null, "is_own": false,
            "voices": ["af_heart", "am_adam"], "voice_names": {"af_heart": "Heart (US)", "am_adam": null}},
           {"id": "system-say", "label": "System Voice", "company": null, "missing": null, "download": null, "is_own": false, "voices": []}],
         "ai_interruption_modes": [{"id": "polite", "label": "Wait till I finish", "description": "Never talks over you."},
           {"id": "coach", "label": "Coach", "description": "Jumps in for corrections.", "allow_mid_sentence_interjection": true}],
         "active": {"voice_engine_id": "\(live)", "stt_engine_id": "\(hears)", "hears_why": \(words(why)), "tts_engine_id": "\(speaks)", "tts_voice": "af_heart", "ai_interruption_mode": "polite"},
         "goes_to": \(goesTo),
         "changed_by_other": \(changedByOther),
         "forgotten_keys": \(forgottenKeys)}
        """
    }

    static func snapshot(_ answer: String) throws -> VoiceStackSnapshot { try JSONDecoder().decode(VoiceStackSnapshot.self, from: Data(answer.utf8)) }

    /// The row of one test, with a service of its own.
    static func row(_ service: MadeUpService, _ models: SpeechModels? = nil, agreed: Set<String> = []) async throws -> WhoHearsOrSpeaks {
        let state = try OpenedScreensTests().sampleState(in: "ai.xdive.tests.voice-stack.\(UUID().uuidString)")
        state.consent = Disclosure.Consent(accepted: agreed)
        let store = VoiceStackStore(serviceBaseURL: service.url)
        await store.refresh()
        return WhoHearsOrSpeaks(part: .hearing, state: state, store: store, models: models ?? SpeechModels())
    }

    @Test func whoCanComesFirstThenWhoCanBeDownloadedAndWhoCantSaysWhy() throws {
        let now = try Self.snapshot(Self.answer(isHere: false)), options = VoiceEngine.options(now.engines(.hearing))
        #expect(options.map(\.label) == ["Studio Mac", "Scribe", "Parakeet", "Whisper"])
        #expect(options.map(\.isEnabled) == [true, true, true, false])
        #expect(options.map(\.isDividerBefore) == [false, false, true, true])
        #expect(options[2].subtitle == "\(Int64(697_000_000).formatted(.byteCount(style: .file))) to download" && options[3].subtitle == "Needs a key")
        #expect(VoiceEngine.options(now.engines(.hearing), canDownload: false).map(\.isEnabled) == [true, true, false, false], "one download at a time")
        #expect(now.engine(.speaking, "kokoro-82m")?.voiceOptions.map(\.label) == ["Heart", "Am Adam"])
        #expect(VoiceStackStore.friendlyVoiceLabel("record:voice:kokoro-af_heart") == "Heart")
    }

    @Test func thePickedOneSaysWhyItCant() throws {
        #expect(try Self.snapshot(Self.answer()).trouble(.hearing) == nil && Self.snapshot(Self.answer()).trouble(.speaking) == nil)
        #expect(try Self.snapshot(Self.answer(why: "Studio Mac can't be reached. Parakeet hears you.")).trouble(.hearing) == "Studio Mac can't be reached. Parakeet hears you.")
        #expect(try Self.snapshot(Self.answer(kokoroLacks: "Isn't running")).trouble(.speaking) == "Kokoro isn't running.")
        #expect(try Self.snapshot(Self.answer(speaks: "gone")).trouble(.speaking) == "Its server is gone. Pick another one.")
    }

    @Test func aMissingPickLeavesTheAvailableChoices() throws {
        let now = try Self.snapshot(Self.answer(hears: "gone", speaks: "gone"))
        for part in [VoicePart.hearing, .speaking] {
            #expect(now.trouble(part) == "Its server is gone. Pick another one.")
            let options = VoiceEngine.options(now.engines(part))
            #expect(options.contains { $0.isEnabled })
            #expect(!options.contains { $0.value == "gone" })
        }
    }

    @Test func voiceSettingsFollowTheServiceWhenItMoves() async throws {
        let old = try MadeUpService { _ in (200, Self.answer()) }
        let moved = try MadeUpService { _ in (200, Self.answer(hears: "scribe")) }
        let store = VoiceStackStore(serviceBaseURL: old.url)
        await store.refresh()
        store.ownerConnection = { _ in (moved.url, "test-token") }
        await store.refresh()
        #expect(store.snapshot?.picked(.hearing) == "scribe")
        await store.update(["stt_engine_id": "scribe"])
        #expect(old.questions.map(\.token) == [nil])
        #expect(moved.questions.map(\.line) == ["GET /api/voice-stack", "POST /api/voice-stack"])
        #expect(moved.questions.allSatisfy { $0.token == "Bearer test-token" })
    }

    @Test func aPickReachesTheServiceAndWhoGetsWhatFollows() async throws {
        let service = try MadeUpService { question in
            question.line.hasPrefix("GET") ? (200, Self.answer()) : (200, Self.answer(hears: "scribe", goesTo: #"{"voice": "ElevenLabs"}"#))
        }
        let row = try await Self.row(service, agreed: ["ElevenLabs"])
        var goesTo: Disclosure.GoesTo?
        row.store.onGoesTo = { goesTo = $0 }
        #expect(row.asksFor("scribe") == nil && row.asksFor("mine") == nil)
        #expect(await row.pick("scribe") == nil)
        #expect(service.questions.last?.line == "POST /api/voice-stack" && service.questions.last?.body["stt_engine_id"] as? String == "scribe")
        #expect(row.store.snapshot?.picked(.hearing) == "scribe" && goesTo == ["voice": "ElevenLabs"])
    }

    @Test func changingLiveAsksFirstAndUsesTheNewRecipients() async throws {
        let service = try MadeUpService { request in
            if request.line.hasPrefix("GET") { return (200, Self.answer()) }
            return (200, Self.answer(goesTo: #"{"voice":"Google"}"#).replacingOccurrences(of: #""voice_engine_id": "here""#, with: #""voice_engine_id": "gemini""#))
        }
        let hearing = try await Self.row(service)
        let row = WhoHearsOrSpeaks(part: .live, state: hearing.state, store: hearing.store, models: hearing.models)
        #expect(row.asksFor("gemini") == "Google" && row.asksFor("here") == nil)
        var changed: [Disclosure.GoesTo] = []
        row.store.onLiveChange = { changed.append($0) }
        row.state.consent.accept(["Google"])
        #expect(row.asksFor("gemini") == nil)
        #expect(await row.pick("gemini") == nil)
        #expect(changed == [["voice": "Google"]])
        #expect(service.questions.last?.body["voice_engine_id"] as? String == "gemini")
    }

    /// The page asks when `asksFor` names somebody, and only its yes picks.
    @Test func somebodyOutsideIsAskedForFirst() async throws {
        let service = try MadeUpService { _ in (200, Self.answer()) }
        let row = try await Self.row(service)
        #expect(row.asksFor("scribe") == "ElevenLabs")
        #expect(row.asksFor("mine") == nil && row.asksFor("parakeet-tdt-0.6b-v3") == nil, "what stays here needs no question")
        #expect(service.questions.map(\.line) == ["GET /api/voice-stack"] && row.store.snapshot?.picked(.hearing) == "mine")
    }

    /// A service that knows Parakeet as soon as `here` exists.
    private static func downloads(_ here: URL) throws -> MadeUpService {
        try MadeUpService { question in
            let isHere = FileManager.default.fileExists(atPath: here.path)
            return (200, Self.answer(hears: question.body["stt_engine_id"] as? String ?? "mine", isHere: isHere))
        }
    }

    @Test func whoIsDownloadedIsPickedOnceTheyAreHere() async throws {
        let here = FileManager.default.temporaryDirectory.appendingPathComponent("parakeet-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: here) }
        let service = try Self.downloads(here)
        let models = SpeechModelsTests.models(#"[ "$2" = install ] && echo "progress 0.42" && sleep 0.3 && touch "$here" && echo ready"#, here: here)
        let row = try await Self.row(service, models)
        async let problem = row.pick("parakeet-tdt-0.6b-v3")
        await SpeechModelsTests.wait { models.coming?.part == 0.42 }
        #expect(models.coming?.group == "parakeet:v3:hearing")
        #expect(row.store.snapshot?.picked(.hearing) == "mine" && !service.questions.contains { $0.line.hasPrefix("POST") }, "until then nothing changes")
        #expect(await problem == nil)
        #expect(row.store.snapshot?.picked(.hearing) == "parakeet-tdt-0.6b-v3")
    }

    @Test func aCancelledDownloadLeavesThePick() async throws {
        let here = FileManager.default.temporaryDirectory.appendingPathComponent("parakeet-\(UUID().uuidString)")
        let service = try Self.downloads(here)
        let models = SpeechModelsTests.models(#"[ "$2" = install ] && echo "progress 0.1" && exec sleep 30"#, here: here)
        let row = try await Self.row(service, models)
        async let problem = row.pick("parakeet-tdt-0.6b-v3")
        await SpeechModelsTests.wait { models.coming?.part == 0.1 }
        models.cancel()
        #expect(await problem == nil)
        #expect(row.store.snapshot?.picked(.hearing) == "mine" && !service.questions.contains { $0.line.hasPrefix("POST") })
    }

    @Test func aDictationNobodyCouldWriteDownSaysWhy() async throws {
        let state = try OpenedScreensTests().sampleState(in: "ai.xdive.tests.dictation-why")
        let session = ClientSession(config: SessionConfig())
        state.session = session
        state.wire(session)
        var why: [String] = []
        session.events.error = { why.append($0.message) }
        func hears(_ data: JSONValue) { _ = state.handleRawSessionEnvelope(Envelope(type: "dictation.final", ts: 0, data: data)) }
        hears(["text": "", "auto_send": false, "why": "Whisper needs a key for OpenAI."])
        #expect(why == ["Whisper needs a key for OpenAI."] && state.dictationFinalEvent == nil)
        hears(["text": "open Notes", "auto_send": false])
        #expect(why.count == 1 && state.dictationFinalEvent?.text == "open Notes")
    }

    @Test func thePageHasOneRowForEachAndNoneOfTheOldOnes() async throws {
        let service = try MadeUpService { _ in (200, Self.answer()) }
        let row = try await Self.row(service, SpeechModelsTests.models(#"echo "parakeet:v3:hearing 0""#))
        let settings = FileManager.default.temporaryDirectory.appendingPathComponent("voice-page-\(UUID().uuidString).json")
        let page = SettingsVoicePane(state: row.state, capabilities: CapabilitiesSettingsStore(fileURL: settings), store: row.store, models: row.models, navigation: SettingsNavigationState(selectedPane: .voice))
        let window = hidden(page, size: CGSize(width: 820, height: 1500))
        try await withAScreenReader {
            try await settle(window, 12)
            let words = labels(in: window.contentView)
            for title in ["Microphone", "How xdive hears you", "Read answers out loud", "How your AIs sound", "Voice", "Speed", "When you talk live", "When they may interrupt you", "Stay quiet while I talk to a camera"] {
                #expect(words.contains(title), "\(title) in \(words)")
            }
            for gone in ["Audio format", "Language", "Test voice", "Speech recognition", "Your own engine", "Voice stays on this computer", "Live voice engine"] {
                #expect(!words.contains(gone), "\(gone)")
            }
        }
    }

    @MainActor @Test func decodesDynamicSttTtsAndCustomOpenDataInterruptionModes() throws {
        let json = """
        {
          "ok": true,
          "stt_engines": [
            {
              "id": "parakeet-ultra",
              "label": "Parakeet Ultra (Moondream CC-BY-4.0 Apple Neural Engine / MLX)",
              "backend": "fluidaudio_coreml",
              "installed": true,
              "ready": true,
              "authoritative_for_commit": true,
              "languages": ["en", "es"]
            }
          ],
          "tts_engines": [
            {
              "id": "caramel-2",
              "label": "Caramel 2 (Conversational)",
              "protocol": "openai_audio_speech",
              "default_base_url": "http://127.0.0.1:8183/v1",
              "voices": ["caramel-2-female", "caramel-2-male"],
              "default_voice": "caramel-2-female",
              "tones": ["normal", "happy"],
              "default_tone": "normal",
              "languages": ["en", "ja"],
              "default_language": "en",
              "reachable": true
            }
          ],
          "ai_interruption_modes": [
            {
              "id": "polite",
              "label": "Polite (wait till I finish)",
              "description": "Never talks over you; waits until you stop speaking.",
              "allow_mid_sentence_interjection": false,
              "min_pause_ms": 0,
              "max_interjection_words": 0,
              "trigger_kinds": []
            },
            {
              "id": "coach_strict",
              "label": "Coach Strict",
              "description": "Jumps in quickly for corrections.",
              "allow_mid_sentence_interjection": true,
              "min_pause_ms": 180,
              "max_interjection_words": 6,
              "trigger_kinds": ["form_error"]
            }
          ],
          "active": {
            "stt_engine_id": "parakeet-ultra",
            "tts_engine_id": "caramel-2",
            "tts_url": "http://127.0.0.1:8183/v1",
            "tts_voice": "caramel-2-male",
            "tts_tone": "happy",
            "tts_language": "ja",
            "ai_interruption_mode": "coach_strict"
          }
        }
        """
        let snap = try JSONDecoder().decode(VoiceStackSnapshot.self, from: Data(json.utf8))
        #expect(snap.engines(.hearing).map(\.id) == ["parakeet-ultra"])
        #expect(snap.engines(.speaking).map(\.id) == ["caramel-2"])
        #expect(snap.engines(.speaking).first?.voices == ["caramel-2-female", "caramel-2-male"])
        #expect(snap.voices?.map(\.id) == ["caramel-2-female", "caramel-2-male"])
        #expect(snap.voices?.allSatisfy { $0.engine == "caramel-2" } == true)
        #expect(snap.voices?.filter(\.default).map(\.id) == ["caramel-2-male"])
        #expect(snap.ai_interruption_modes?.map(\.id) == ["polite", "coach_strict"])
        #expect(snap.active.ai_interruption_mode == "coach_strict")
        #expect(VoiceStackStore.friendlyVoiceLabel("caramel-2-male") == "Caramel 2 Male")
        #expect(VoiceStackStore.friendlyVoiceLabel("record:voice:kokoro-af_heart") == "Heart")
    }

    @Test func enginesThatCannotRunSayWhyAndCannotBePicked() {
        let options = VoiceEngine.options([
            VoiceEngine(id: "cloud", label: "GPT Live", missing: "Needs a key (OPENAI_API_KEY)"),
            VoiceEngine(id: "local", label: "xdive"),
            VoiceEngine(id: "big", label: "Omni", missing: "Its server is not running"),
        ])
        #expect(options.map(\.value) == ["local", "cloud", "big"])
        #expect(options.map(\.isEnabled) == [true, false, false])
        #expect(options.map(\.subtitle) == [nil, "Needs a key (OPENAI_API_KEY)", "Its server is not running"])
        #expect(options.map(\.isDividerBefore) == [false, true, false])
    }

    @Test func anExternalVoiceChangeShowsANoticeAndTakeItBackOrCloseCallsTheOwnerRoute() async throws {
        let changeJSON = #"{"mark":"m1","by":"Emma","parts":["hears"],"places":{"hears":"your server at 10.0.0.4"},"text":"Emma picked who hears you: your server at 10.0.0.4."}"#
        let service = try MadeUpService { request in
            if request.line == "POST /api/voice-stack/change" {
                let takeBack = request.body["take_back"] as? Bool ?? false
                return (200, Self.answer(generation: 2, hears: takeBack ? "parakeet-tdt-0.6b-v3" : "mine"))
            }
            return (200, Self.answer(generation: 1, hears: "mine", changedByOther: changeJSON))
        }
        let state = try OpenedScreensTests().sampleState(in: "ai.xdive.tests.voice-notice.\(UUID().uuidString)")
        var now = 100.0
        state.overlay.model.clock = { now }
        state.overlay.model.injectedReason = { nil }
        state.isReplayedInput = { false }
        state.autoStartBrain = true
        state.brainURL = "ws://127.0.0.1:8765/v1/session"
        state.ensureBrain = { _, done in done(.started) }
        state.decisionsBaseURLOverride = service.url
        state.scheduleReconnect = { _, _ in }
        state.voiceStack.ownerConnection = { _ in (service.url, "owner-secret") }

        // 1. An app opened later learns about the unanswered change through its real startup path (serveOnly -> hearWhoIsHere).
        state.serveOnly()
        await SpeechModelsTests.wait { state.overlay.model.notice != nil }
        let first = try #require(state.overlay.model.notice)
        #expect(first.text == "Emma picked who hears you: your server at 10.0.0.4.")
        #expect(first.button == "Undo" && first.close == "Keep")

        // Also test the .work startup path (session.created on a wired session).
        let workState = try OpenedScreensTests().sampleState(in: "ai.xdive.tests.voice-notice-work.\(UUID().uuidString)")
        workState.consent = Disclosure.Consent(accepted: Set(workState.recipients))
        workState.ensureBrain = { _, _ in }
        workState.decisionsBaseURLOverride = service.url
        workState.scheduleReconnect = { _, _ in }
        workState.voiceStack.ownerConnection = { _ in (service.url, "owner-secret") }
        let workSession = ClientSession(config: SessionConfig())
        workState.session = workSession
        workState.wire(workSession)
        workSession.handle(try Envelope.decode(#"{"type":"session.created","id":"evt_1","ts":1,"data":{"session":"s1","voice_local":true,"goes_to":{}}}"#))
        await SpeechModelsTests.wait { workState.overlay.model.notice?.text == "Emma picked who hears you: your server at 10.0.0.4." }

        // 2. An AI-injected click on either button is ignored and sends nothing.
        now += 1
        state.overlay.model.injectedReason = { "xdive was posting input" }
        state.overlay.model.answerNotice(true)
        state.overlay.model.answerNotice(false)
        #expect(state.overlay.model.notice != nil)
        #expect(!service.questions.contains { $0.line == "POST /api/voice-stack/change" })

        // 3. The person presses "Undo": sends POST /api/voice-stack/change with take_back: true, mark, and owner token.
        state.overlay.model.injectedReason = { nil }
        state.overlay.model.answerNotice(true)
        await SpeechModelsTests.wait { state.voiceStack.snapshot?.picked(.hearing) == "parakeet-tdt-0.6b-v3" && state.overlay.model.notice == nil }
        let takeBackReq = try #require(service.questions.last { $0.line == "POST /api/voice-stack/change" })
        #expect(takeBackReq.body["take_back"] as? Bool == true)
        #expect(takeBackReq.body["mark"] as? String == "m1")
        #expect(takeBackReq.token == "Bearer owner-secret")
        #expect(state.voiceStack.snapshot?.changed_by_other == nil)

        // 4. A live broadcast ("voice_stack:updated") for a change on this Mac shows the notice, and closing it keeps the change.
        let localChangeJSON = #"{"mark":"m2","by":"Emma","parts":["hears"],"places":{"hears":"on this Mac"},"text":"Emma picked who hears you: on this Mac."}"#
        let rawSnap = try JSONSerialization.jsonObject(with: Data(Self.answer(generation: 3, hears: "mine", changedByOther: localChangeJSON).utf8))
        state.handleCoordinatorActivityEvent(type: "voice_stack:updated", payload: ["type": "voice_stack:updated", "voice_stack": rawSnap])
        let second = try #require(state.overlay.model.notice)
        #expect(second.text == "Emma picked who hears you: on this Mac.")
        now += 1
        state.overlay.model.answerNotice(false)
        await SpeechModelsTests.wait { state.overlay.model.notice == nil }
        let keepReq = try #require(service.questions.last { $0.line == "POST /api/voice-stack/change" })
        #expect(keepReq.body["take_back"] as? Bool == false)
        #expect(keepReq.body["mark"] as? String == "m2")
        #expect(state.voiceStack.snapshot?.picked(.hearing) == "mine")
    }

    /// Point 9: a notice goes only after the service takes the answer; on failure it stays with plain words and can be pressed again.
    @Test func aNoticeStaysWithAPlainErrorWhenTheServiceFailsAndCanBePressedAgain() async throws {
        let lock = NSLock()
        var attempts = 0
        let changeJSON = #"{"by":"Emma","parts":["hears"],"places":{"hears":"your server at 10.0.0.4"},"text":"Emma picked who hears you: your server at 10.0.0.4."}"#
        let service = try MadeUpService { request in
            if request.line == "POST /api/voice-stack/change" {
                let n = lock.withLock { attempts += 1; return attempts }
                if n == 1 { return (500, #"{"ok":false,"error":"disk full"}"#) }
                return (200, Self.answer(generation: 2, hears: "parakeet-tdt-0.6b-v3"))
            }
            return (200, Self.answer(generation: 1, hears: "mine", changedByOther: changeJSON))
        }
        let state = try OpenedScreensTests().sampleState(in: "ai.xdive.tests.notice-retry.\(UUID().uuidString)")
        var now = 100.0
        state.overlay.model.clock = { now }
        state.overlay.model.injectedReason = { nil }
        state.isReplayedInput = { false }
        state.voiceStack.ownerConnection = { _ in (service.url, "owner-secret") }

        state.voiceStack.apply(try Self.snapshot(Self.answer(generation: 1, hears: "mine", changedByOther: changeJSON)))
        #expect(state.overlay.model.notice?.text == "Emma picked who hears you: your server at 10.0.0.4.")
        now += 1
        state.overlay.model.answerNotice(true)
        await SpeechModelsTests.wait { state.overlay.model.notice?.problem != nil && state.overlay.model.notice?.busy == false }
        let failed = try #require(state.overlay.model.notice)
        #expect(failed.problem == "Couldn't undo it. Try again.")

        // Pressing again sends a second request and clears the notice once the service takes it.
        state.overlay.model.answerNotice(true)
        await SpeechModelsTests.wait { state.overlay.model.notice == nil }
        #expect(state.voiceStack.snapshot?.picked(.hearing) == "parakeet-tdt-0.6b-v3")
        #expect(lock.withLock { attempts } == 2)
    }

    /// Point 10: two notices never overwrite each other; the waiting one shows after the first is answered.
    @Test func twoNoticesWaitInOrderWithoutOverwritingEachOther() async throws {
        let changeJSON = #"{"by":"Emma","parts":["hears"],"places":{"hears":"on this Mac"},"text":"Emma picked who hears you: on this Mac."}"#
        let state = try OpenedScreensTests().sampleState(in: "ai.xdive.tests.notice-queue.\(UUID().uuidString)")
        var now = 100.0
        state.overlay.model.clock = { now }
        state.overlay.model.injectedReason = { nil }
        state.isReplayedInput = { false }
        state.mode = .guide

        state.modeHeld()
        let first = try #require(state.overlay.model.notice)
        #expect(first.text == "Your AIs can't click or type right now.")

        state.voiceStack.apply(try Self.snapshot(Self.answer(generation: 2, hears: "mine", changedByOther: changeJSON)))
        #expect(state.overlay.model.notice?.text == "Your AIs can't click or type right now.", "second notice must wait")

        now += 1
        state.overlay.model.answerNotice(false)
        #expect(state.overlay.model.notice?.text == "Emma picked who hears you: on this Mac.")

        // A non-quiet mode notice goes in front of a waiting quiet voice notice, and clearing it leaves the voice notice.
        state.mode = .background
        state.mode = .guide
        state.modeHeld()
        #expect(state.overlay.model.notice?.text == "Your AIs can't click or type right now.")
        #expect(state.overlay.model.quietNotices.map(\.text) == ["Emma picked who hears you: on this Mac."])
        state.mode = .background
        #expect(state.overlay.model.notice?.text == "Emma picked who hears you: on this Mac.")
        state.overlay.model.clearNotice(id: "voice-stack-change")
        #expect(state.overlay.model.notice == nil)
    }

    /// Point 12: a slower answer never replaces a newer generation (GET, POST, and broadcast).
    @Test func aSlowerAnswerNeverReplacesANewerGeneration() async throws {
        let getArrived = DispatchSemaphore(value: 0)
        let getRelease = DispatchSemaphore(value: 0)
        let postArrived = DispatchSemaphore(value: 0)
        let postRelease = DispatchSemaphore(value: 0)
        let service = try MadeUpService { request in
            if request.line.hasPrefix("GET") {
                getArrived.signal()
                getRelease.wait()
                return (200, Self.answer(generation: 2, hears: "mine"))
            }
            postArrived.signal()
            postRelease.wait()
            return (200, Self.answer(generation: 3, hears: "mine"))
        }
        let store = VoiceStackStore(serviceBaseURL: service.url)

        // 1. Stale GET (gen 2) when gen 3 is already held: gen 3 stays.
        store.apply(try Self.snapshot(Self.answer(generation: 3, hears: "scribe")))
        let staleGet = Task { await store.refresh() }
        await Task.detached { getArrived.wait() }.value
        getRelease.signal()
        await staleGet.value
        #expect(store.snapshot?.generation == 3 && store.snapshot?.picked(.hearing) == "scribe")

        // 2. Stale broadcast (gen 2) after gen 3: gen 3 stays.
        store.apply(try Self.snapshot(Self.answer(generation: 2, hears: "mine")))
        #expect(store.snapshot?.generation == 3 && store.snapshot?.picked(.hearing) == "scribe")

        // 3. Slow POST (gen 3) overtaken by broadcast (gen 4): gen 4 stays.
        let slowPost = Task { await store.update(["stt_engine_id": "mine"]) }
        await Task.detached { postArrived.wait() }.value
        store.apply(try Self.snapshot(Self.answer(generation: 4, hears: "parakeet-tdt-0.6b-v3")))
        postRelease.signal()
        _ = await slowPost.value
        #expect(store.snapshot?.generation == 4 && store.snapshot?.picked(.hearing) == "parakeet-tdt-0.6b-v3")
    }

    /// Point 13: after the activity socket drops and comes back, the voice stack is read again.
    @Test func theVoiceStackIsReadAgainWhenTheActivitySocketComesBack() async throws {
        let lock = NSLock()
        var phase = 1
        let changeJSON = #"{"by":"Emma","parts":["hears"],"places":{"hears":"your server at 10.0.0.4"},"text":"Emma picked who hears you: your server at 10.0.0.4."}"#
        let service = try MadeUpService { _ in
            let current = lock.withLock { phase }
            if current == 1 {
                return (200, Self.answer(generation: 2, hears: "parakeet-tdt-0.6b-v3"))
            }
            // Generation starts at 1 after a service restart too.
            return (200, Self.answer(generation: 1, hears: "mine", changedByOther: changeJSON))
        }
        let line1 = try await ActivityLine()
        let state = try OpenedScreensTests().sampleState(in: "ai.xdive.tests.ws-reconnect.\(UUID().uuidString)")
        state.autoStartBrain = false
        state.decisionsBaseURLOverride = URL(string: "http://127.0.0.1:\(line1.port)/")
        state.voiceStack.ownerConnection = { _ in (service.url, "owner-secret") }
        state.scheduleReconnect = { _, work in DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: work) }

        state.hearWhoIsHere()
        await SpeechModelsTests.wait { line1.isHeard && state.voiceStack.snapshot?.picked(.hearing) == "parakeet-tdt-0.6b-v3" }
        let getsBeforeDrop = service.questions.filter { $0.line == "GET /api/voice-stack" }.count
        #expect(state.overlay.model.notice == nil)

        // Drop the activity socket, change what the service reports, and bring the socket back on the same port.
        lock.withLock { phase = 2 }
        line1.end()
        let line2 = try await ActivityLine(port: line1.port)
        defer { line2.end() }
        await SpeechModelsTests.wait {
            service.questions.filter { $0.line == "GET /api/voice-stack" }.count > getsBeforeDrop
                && state.overlay.model.notice?.text == "Emma picked who hears you: your server at 10.0.0.4."
        }
        #expect(state.voiceStack.snapshot?.picked(.hearing) == "mine")
    }

    /// Round 3, point 1: when Emma's notice is on screen and Juno changes something before the press arrives,
    /// the service refuses with 409 + current state, nothing is kept or taken back, and the app shows Juno's new sentence waiting for a fresh press.
    @Test func aStaleNoticePressShowsTheNewChangeWithoutKeepingOrTakingBack() async throws {
        let emmaJSON = #"{"mark":"m-emma","by":"Emma","parts":["hears"],"places":{"hears":"on this Mac"},"text":"Emma picked who hears you: on this Mac."}"#
        let bothJSON = #"{"mark":"m-juno","by":"Juno","parts":["hears","live"],"places":{"hears":"on this Mac","live":"Google"},"text":"Emma picked who hears you: on this Mac. Juno picked who hears you live: Google."}"#
        let service = try MadeUpService { request in
            if request.line == "POST /api/voice-stack/change" {
                let mark = request.body["mark"] as? String
                if mark != "m-juno" {
                    let stale = Self.answer(generation: 2, live: "gemini", hears: "mine", changedByOther: bothJSON)
                        .replacingOccurrences(of: #""ok": true"#, with: #""ok": false, "error": "Something else changed while you were looking.""#)
                    return (409, stale)
                }
                return (200, Self.answer(generation: 3, live: "here", hears: "parakeet-tdt-0.6b-v3"))
            }
            return (200, Self.answer(generation: 1, hears: "mine", changedByOther: emmaJSON))
        }
        let state = try OpenedScreensTests().sampleState(in: "ai.xdive.tests.stale-mark.\(UUID().uuidString)")
        var now = 100.0
        state.overlay.model.clock = { now }
        state.overlay.model.injectedReason = { nil }
        state.isReplayedInput = { false }
        state.voiceStack.ownerConnection = { _ in (service.url, "owner-secret") }

        state.voiceStack.apply(try Self.snapshot(Self.answer(generation: 1, hears: "mine", changedByOther: emmaJSON)))
        #expect(state.overlay.model.notice?.text == "Emma picked who hears you: on this Mac.")
        #expect(state.overlay.model.notice?.mark == "m-emma")

        // Person clicks Keep for Emma's notice after Juno changed live -> 409 returns current state; notice updates and waits for a new press.
        now += 1
        state.overlay.model.answerNotice(false)
        await SpeechModelsTests.wait { state.overlay.model.notice?.mark == "m-juno" && state.overlay.model.notice?.busy == false }
        let updated = try #require(state.overlay.model.notice)
        #expect(updated.text == "Emma picked who hears you: on this Mac. Juno picked who hears you live: Google.")
        #expect(updated.problem == nil)
        #expect(state.voiceStack.snapshot?.picked(.live) == "gemini")
        let firstPress = try #require(service.questions.last { $0.line == "POST /api/voice-stack/change" })
        #expect(firstPress.body["mark"] as? String == "m-emma")

        // A fresh press after seeing the new sentence sends the new mark and succeeds.
        now += 1
        state.overlay.model.answerNotice(true)
        await SpeechModelsTests.wait { state.overlay.model.notice == nil }
        let secondPress = try #require(service.questions.last { $0.line == "POST /api/voice-stack/change" })
        #expect(secondPress.body["mark"] as? String == "m-juno" && secondPress.body["take_back"] as? Bool == true)
        #expect(state.voiceStack.snapshot?.picked(.live) == "here")
    }

    /// Sizes and licences are for whoever builds these. Two that are called the same keep what tells them apart.
    @Test func anEngineIsCalledWhatPeopleCallIt() throws {
        let rows = #"[{"id":"a","label":"Pokka Mini (162MB Apache-2.0 Streaming TTS)"},{"id":"b","label":"Basic hearing"},{"id":"c","label":"LFM3 (Q4)"},{"id":"d","label":"LFM3 (Q8)"}]"#
        let engines = try JSONDecoder().decode([VoiceEngine].self, from: Data(rows.utf8))
        #expect(engines.map(\.name) == ["Pokka Mini", "Basic hearing", "LFM3", "LFM3"])
        #expect(VoiceEngine.options(engines).map(\.label) == ["Pokka Mini", "Basic hearing", "LFM3 (Q4)", "LFM3 (Q8)"])
    }

    /// Round 3, point 5: a removed server's key stays in Keychain while waiting and on Take it back,
    /// and leaves Keychain when Keep is pressed or when the person removes the server directly.
    @Test func aRemovedServersKeyLeavesKeychainOnKeepAndDirectRemovalButStaysWhileWaiting() async throws {
        let removeJSON = #"{"mark":"m-rem","by":"Emma","parts":[],"places":{},"text":"Emma took Box off your list."}"#
        let service = try MadeUpService { request in
            if request.line == "POST /api/voice-stack/change" {
                let takeBack = request.body["take_back"] as? Bool ?? false
                if takeBack {
                    return (200, Self.answer(generation: 2))
                }
                return (200, Self.answer(generation: 4, forgottenKeys: #"["BYO_API_KEY_OWN_BOX", "OPENAI_API_KEY"]"#))
            }
            if request.line == "POST /api/voice-stack/register" {
                return (200, Self.answer(generation: 5, forgottenKeys: #"["BYO_API_KEY_OWN_MINE"]"#))
            }
            return (200, Self.answer(generation: 1))
        }
        let state = try OpenedScreensTests().sampleState(in: "ai.xdive.tests.keychain-cleanup.\(UUID().uuidString)")
        var now = 100.0
        state.overlay.model.clock = { now }
        state.overlay.model.injectedReason = { nil }
        state.isReplayedInput = { false }
        state.voiceStack.ownerConnection = { _ in (service.url, "owner-secret") }
        var deleted: [String] = []
        state.deleteSavedKey = { deleted.append($0) }

        // 1. AI removes Box: while waiting, key is NOT deleted from Keychain.
        state.voiceStack.apply(try Self.snapshot(Self.answer(generation: 1, changedByOther: removeJSON)))
        #expect(deleted.isEmpty)

        // 2. Take it back: key is still NOT deleted from Keychain.
        now += 1
        state.overlay.model.answerNotice(true)
        await SpeechModelsTests.wait { state.overlay.model.notice == nil }
        #expect(deleted.isEmpty)

        // 3. AI removes Box again and person clicks Keep: only BYO_API_KEY_OWN_BOX is deleted (never company keys).
        // Every change has a mark of its own, as from the service: the first answer may still be on its way.
        let removedAgain = removeJSON.replacingOccurrences(of: "m-rem", with: "m-rem-again")
        state.voiceStack.apply(try Self.snapshot(Self.answer(generation: 3, changedByOther: removedAgain)))
        now += 1
        state.overlay.model.answerNotice(false)
        await SpeechModelsTests.wait { state.overlay.model.notice == nil }
        #expect(deleted == ["BYO_API_KEY_OWN_BOX"])

        // 4. Person removes a maker directly: its key leaves Keychain too.
        #expect(await state.voiceStack.removeServer("maker", "own-mine"))
        #expect(deleted == ["BYO_API_KEY_OWN_BOX", "BYO_API_KEY_OWN_MINE"])
    }

    @Test func liveSettingsLetsThePersonAddALiveServerWithWsHintAndDialect() async throws {
        let service = try MadeUpService { _ in (200, Self.answer()) }
        let hearing = try await Self.row(service)
        let liveRow = WhoHearsOrSpeaks(part: .live, state: hearing.state, store: hearing.store, models: hearing.models, isAdding: true)
        let canAdd = Mirror(reflecting: liveRow.body).children.first { $0.label == "canAddServer" }?.value as? Bool
        #expect(canAdd == true)

        let window = hidden(liveRow, size: CGSize(width: 820, height: 420))
        try await withAScreenReader {
            try await settle(window, 12)
            let words = labels(in: window.contentView)
            #expect(words.contains { $0.hasPrefix("Address (e.g. ws") }, "expected ws/wss hint in \(words)")
        }

        let whoDoesIt = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/XdiveApp/WhoDoesIt.swift")
        let source = try String(contentsOf: whoDoesIt, encoding: .utf8)
        #expect(source.contains("openai_realtime_ws"))

        let result = await liveRow.addServer("Studio Live", "wss://192.168.1.20:8790/live", "live-1")
        #expect(result.problem == nil && result.pick != nil)
        let req = try #require(service.questions.last { $0.line == "POST /api/voice-stack/register" })
        #expect(req.body["kind"] as? String == "voice")
        #expect(req.body["wire_dialect"] as? String == "openai_realtime_ws")
        #expect(req.body["base_url"] as? String == "wss://192.168.1.20:8790/live")
        #expect(req.body["model"] as? String == "live-1")
    }

    @Test func changingLiveServerConnectionDetailsReconnectsAndUnchangedLiveDoesNot() async throws {
        func liveJSON(
            generation: Int,
            address: String = "wss://10.0.0.4/live",
            dialect: String = "openai_realtime_ws",
            model: String = "live-v1",
            adapter: String = "custom_a",
            label: String = "Box",
            hears: String = "mine",
            changedByOther: String = "null"
        ) -> String {
            """
            {"ok": true,
             "generation": \(generation),
             "voice_engines": [{
               "id": "mine-live",
               "label": "\(label)",
               "company": "your server at 10.0.0.4",
               "base_url": "\(address)",
               "default_base_url": "\(address)",
               "wire_dialect": "\(dialect)",
               "model": "\(model)",
               "transport_adapter_id": "\(adapter)",
               "is_own": true,
               "missing": null
             }],
             "stt_engines": [],
             "tts_engines": [],
             "ai_interruption_modes": [],
             "active": {"voice_engine_id": "mine-live", "stt_engine_id": "\(hears)", "tts_engine_id": "kokoro-82m"},
             "goes_to": {"voice": "your server at 10.0.0.4"},
             "changed_by_other": \(changedByOther)}
            """
        }

        let restoredJSON = liveJSON(generation: 7)
        let service = try MadeUpService { request in
            if request.line == "POST /api/voice-stack/change" {
                return (200, restoredJSON)
            }
            return (200, restoredJSON)
        }
        let store = VoiceStackStore(serviceBaseURL: service.url)
        var liveChanges = 0
        var goesToChanges = 0
        store.onLiveChange = { _ in liveChanges += 1 }
        store.onGoesTo = { _ in goesToChanges += 1 }

        // First snapshot sets state without reconnecting.
        store.apply(try Self.snapshot(liveJSON(generation: 1)))
        #expect(liveChanges == 0 && goesToChanges == 1)

        // Changing model, dialect, address, or adapter on the same picked id reconnects each time.
        let notice = #"{"mark":"m1","by":"Emma","parts":["live"],"places":{"live":"your server at 10.0.0.4"},"text":"Emma picked who hears you live: Box on your server at 10.0.0.4."}"#
        store.apply(try Self.snapshot(liveJSON(generation: 2, model: "live-v2", changedByOther: notice)))
        #expect(liveChanges == 1)

        store.apply(try Self.snapshot(liveJSON(generation: 3, dialect: "gemini_bidi_ws", model: "live-v2", changedByOther: notice)))
        #expect(liveChanges == 2)

        store.apply(try Self.snapshot(liveJSON(generation: 4, address: "wss://10.0.0.5/live", dialect: "gemini_bidi_ws", model: "live-v2", changedByOther: notice)))
        #expect(liveChanges == 3)

        store.apply(try Self.snapshot(liveJSON(generation: 5, address: "wss://10.0.0.5/live", dialect: "gemini_bidi_ws", model: "live-v2", adapter: "custom_b", changedByOther: notice)))
        #expect(liveChanges == 4)

        // Unrelated changes (hearing pick or label) must not reconnect.
        store.apply(try Self.snapshot(liveJSON(generation: 6, address: "wss://10.0.0.5/live", dialect: "gemini_bidi_ws", model: "live-v2", adapter: "custom_b", label: "Renamed Box", hears: "scribe", changedByOther: notice)))
        #expect(liveChanges == 4 && goesToChanges == 2)

        // Taking it back restores the original live row and reconnects.
        let problem = await store.answerExternalChange(takeBack: true, mark: "m1")
        #expect(problem == nil && liveChanges == 5)
    }
}

/// Loopback WebSocket endpoint for activity reconnect tests.
private final class ActivityLine: @unchecked Sendable {
    let port: UInt16
    private let door: NWListener
    private let lock = NSLock()
    private var lines: [NWConnection] = []

    /// The same port again may still be held for a moment by the line that has just ended, or by whoever tries to reach it.
    init(port: UInt16 = 0) async throws {
        var opened: (NWListener, UInt16)?
        for left in (0 ..< 100).reversed() where opened == nil {
            do { opened = try await Self.opened(port) } catch {
                guard left > 0 else { throw error }
                try await Task.sleep(for: .milliseconds(50))
            }
        }
        (door, self.port) = opened!
        door.newConnectionHandler = { [weak self] line in
            line.start(queue: .global())
            let said = NWConnection.ContentContext(identifier: "state", metadata: [NWProtocolWebSocket.Metadata(opcode: .text)])
            line.send(content: Data(#"{"type": "state", "actors": []}"#.utf8), contentContext: said, completion: .contentProcessed { [weak self] why in
                guard why == nil else { return }
                self?.lock.withLock { self?.lines.append(line) }
            })
        }
    }

    private static func opened(_ port: UInt16) async throws -> (NWListener, UInt16) {
        let how = NWParameters.tcp
        how.requiredInterfaceType = .loopback
        how.allowLocalEndpointReuse = true
        how.defaultProtocolStack.applicationProtocols.insert(NWProtocolWebSocket.Options(), at: 0)
        let door = try NWListener(using: how, on: NWEndpoint.Port(rawValue: port) ?? .any)
        door.newConnectionHandler = { _ in }
        let own: UInt16 = try await withCheckedThrowingContinuation { next in
            door.stateUpdateHandler = { now in
                switch now {
                case .ready: door.stateUpdateHandler = nil; next.resume(returning: door.port!.rawValue)
                case .failed(let why), .waiting(let why): door.stateUpdateHandler = nil; door.cancel(); next.resume(throwing: why)
                default: break
                }
            }
            door.start(queue: .global())
        }
        return (door, own)
    }

    var isHeard: Bool { lock.withLock { !lines.isEmpty } }

    func end() {
        door.cancel()
        lock.withLock { lines }.forEach { $0.forceCancel() }
    }
}
