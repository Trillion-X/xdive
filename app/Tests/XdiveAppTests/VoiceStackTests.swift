import Foundation
import SwiftUI
import Testing
@testable import XdiveApp
@testable import XdiveClient
@testable import XdiveCore

/// Settings > Voice: whoever is picked there hears and speaks, and nobody gets anything before the person has said yes.
@MainActor @Suite struct VoiceStackTests {
    /// What the service answers. `isHere`: Parakeet has been downloaded.
    nonisolated static func answer(hears: String = "mine", why: String? = nil, speaks: String = "kokoro-82m", kokoroLacks: String? = nil, isHere: Bool = true, goesTo: String = "{}", changedByOther: String = "null") -> String {
        func words(_ text: String?) -> String { text.map { #""\#($0)""# } ?? "null" }
        return """
        {"ok": true,
         "generation": 1,
         "voice_engines": [{"id": "here", "label": "xdive on this Mac", "company": null, "missing": null}, {"id": "gemini", "label": "Gemini Live", "company": "Google", "missing": null, "billing_tier": "paid"}],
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
         "active": {"voice_engine_id": "here", "stt_engine_id": "\(hears)", "hears_why": \(words(why)), "tts_engine_id": "\(speaks)", "tts_voice": "af_heart", "ai_interruption_mode": "polite"},
         "goes_to": \(goesTo),
         "changed_by_other": \(changedByOther)}
        """
    }

    static func snapshot(_ answer: String) throws -> VoiceStackSnapshot { try JSONDecoder().decode(VoiceStackSnapshot.self, from: Data(answer.utf8)) }

    /// The row of one test, with a service of its own.
    static func row(_ service: MadeUpService, _ models: SpeechModels? = nil, agreed: Set<String> = []) async throws -> WhoHearsOrSpeaks {
        let state = try OpenedScreensTests().sampleState(in: "ai.xdive.tests.voice-stack.\(UUID().uuidString)")
        state.consent = Disclosure.Consent(accepted: agreed)
        let store = VoiceStackStore(daemonBaseURL: service.url)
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
        let store = VoiceStackStore(daemonBaseURL: old.url)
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
        let changeJSON = #"{"by":"Emma","parts":["hears"],"places":{"hears":"your server at 10.0.0.4"},"text":"Emma picked who hears you: your server at 10.0.0.4."}"#
        let service = try MadeUpService { request in
            if request.line == "POST /api/voice-stack/change" {
                let takeBack = request.body["take_back"] as? Bool ?? false
                return (200, Self.answer(hears: takeBack ? "parakeet-tdt-0.6b-v3" : "mine"))
            }
            return (200, Self.answer(hears: "mine", changedByOther: changeJSON))
        }
        let state = try OpenedScreensTests().sampleState(in: "ai.xdive.tests.voice-notice.\(UUID().uuidString)")
        var now = 100.0
        state.overlay.model.clock = { now }
        state.overlay.model.injectedReason = { nil }
        state.pressedByAnAI = { false }
        state.voiceStack.ownerConnection = { _ in (service.url, "owner-secret") }

        // 1. An app opened later learns about the unanswered change from GET /api/voice-stack.
        await state.voiceStack.refresh()
        let first = try #require(state.overlay.model.notice)
        #expect(first.text == "Emma picked who hears you: your server at 10.0.0.4.")
        #expect(first.button == "Take it back")

        // 2. An AI-injected click on either button is ignored and sends nothing.
        now += 1
        state.overlay.model.injectedReason = { "xdive was posting input" }
        state.overlay.model.answerNotice(true)
        state.overlay.model.answerNotice(false)
        #expect(state.overlay.model.notice != nil)
        #expect(!service.questions.contains { $0.line == "POST /api/voice-stack/change" })

        // 3. The person presses "Take it back": sends POST /api/voice-stack/change with take_back: true and owner token.
        state.overlay.model.injectedReason = { nil }
        state.overlay.model.answerNotice(true)
        await SpeechModelsTests.wait { state.voiceStack.snapshot?.picked(.hearing) == "parakeet-tdt-0.6b-v3" }
        let takeBackReq = try #require(service.questions.last { $0.line == "POST /api/voice-stack/change" })
        #expect(takeBackReq.body["take_back"] as? Bool == true)
        #expect(takeBackReq.token == "Bearer owner-secret")
        #expect(state.voiceStack.snapshot?.changed_by_other == nil)

        // 4. A live broadcast ("voice_stack:updated") for a change on this Mac shows the notice, and closing it keeps the change.
        let localChangeJSON = #"{"by":"Emma","parts":["hears"],"places":{"hears":"on this Mac"},"text":"Emma picked who hears you: on this Mac."}"#
        let rawSnap = try JSONSerialization.jsonObject(with: Data(Self.answer(hears: "mine", changedByOther: localChangeJSON).utf8))
        state.handleCoordinatorActivityEvent(type: "voice_stack:updated", payload: ["type": "voice_stack:updated", "voice_stack": rawSnap])
        let second = try #require(state.overlay.model.notice)
        #expect(second.text == "Emma picked who hears you: on this Mac.")
        state.overlay.model.answerNotice(false)
        await SpeechModelsTests.wait { state.voiceStack.snapshot?.changed_by_other == nil }
        let keepReq = try #require(service.questions.last { $0.line == "POST /api/voice-stack/change" })
        #expect(keepReq.body["take_back"] as? Bool == false)
        #expect(state.voiceStack.snapshot?.picked(.hearing) == "mine")
    }
}
