import Foundation
import Testing
@testable import XdiveApp

@Suite("Voice & Ears Stack Open-DATA Settings Tests")
struct VoiceStackSettingsSectionTests {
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
        #expect(snap.ok == true)
        #expect(snap.sttEngines.count == 1)
        #expect(snap.sttEngines[0].pickerLabel == "Parakeet Ultra")
        #expect(snap.sttEngines[0].ready == true)
        #expect(snap.ttsEngines.count == 1)
        #expect(snap.ttsEngines[0].voices == ["caramel-2-female", "caramel-2-male"])
        #expect(snap.ttsEngines[0].languages == ["en", "ja"])
        #expect(snap.aiInterruptionModes.map(\.id) == ["polite", "coach_strict"])
        #expect(snap.active.aiInterruptionMode == "coach_strict")
        #expect(VoiceStackStore.friendlyVoiceLabel("caramel-2-male") == "Caramel 2 Male")
        #expect(VoiceStackStore.friendlyVoiceLabel("record:voice:kokoro-af_heart") == "Heart")
        #expect(VoiceStackStore.friendlyLanguageLabel("ja") == "Japanese")
    }

    @MainActor @Test func enginesThatCannotRunSayWhyAndCannotBePicked() {
        let options = VoiceStackSettingsSection.engineOptions([
            ("cloud", "GPT Live", "Cloud, paid", "Needs a key (OPENAI_API_KEY)"),
            ("local", "Local voice", "Ready on this Mac", nil),
            ("big", "Omni", "Ready on this Mac", "Its server is not running"),
        ])
        #expect(options.map(\.value) == ["local", "cloud", "big"])
        #expect(options.map(\.isEnabled) == [true, false, false])
        #expect(options.map(\.subtitle) == ["Ready on this Mac", "Needs a key (OPENAI_API_KEY)", "Its server is not running"])
        #expect(options.map(\.isDividerBefore) == [false, true, false])
    }
}
