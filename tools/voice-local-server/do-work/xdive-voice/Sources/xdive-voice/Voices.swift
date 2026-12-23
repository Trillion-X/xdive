import FluidAudio
import Foundation

/// Kokoro's English voices, under the names ../serve.mjs and read-data/tts-engines.json use for them.
enum Voices {
    static let standard = KokoroAneConstants.defaultVoice
    /// US (`a`) and UK (`b`). The library's list also holds voices of other languages.
    static let all = KokoroAneConstants.englishVoices.filter { "ab".contains($0.prefix(1)) }
    static let prefix = "record:voice:kokoro-"

    /// The voice a request names, the standard one when it names none, nil when there is no such voice.
    static func named(_ asked: String?) -> String? {
        guard let asked, !asked.isEmpty, asked != "default" else { return standard }
        let name = asked.hasPrefix(prefix) ? String(asked.dropFirst(prefix.count)) : asked
        return all.contains(name) ? name : nil
    }

    /// `af_heart` is a US woman called Heart.
    static var json: [String: Any] {
        ["voices": ([standard] + all.filter { $0 != standard }).map { voice in
            let female = voice.dropFirst().first == "f"
            let place = voice.first == "b" ? "UK" : "US"
            return [
                "id": prefix + voice, "name": "\(voice.dropFirst(3).capitalized) (\(place) \(female ? "woman" : "man"))",
                "engine": "kokoro", "paid": false, "default": voice == standard, "sex": female ? "female" : "male",
            ] as [String: Any]
        }]
    }
}
