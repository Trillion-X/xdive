import Foundation
import SwiftUI
import XdiveClient
import XdiveCore

// MARK: - Open-DATA Voice & Ears Stack Models (ZERO Hardcoded Model Lists)

struct VoiceStackSttEngine: Codable, Equatable, Identifiable {
    let id: String
    let label: String
    let backend: String?
    let installed: Bool
    let ready: Bool
    let authoritativeForCommit: Bool?
    let languages: [String]

    enum CodingKeys: String, CodingKey {
        case id
        case label
        case displayName = "display_name"
        case backend
        case installed
        case ready
        case authoritativeForCommit = "authoritative_for_commit"
        case languages
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        let decodedLabel = try c.decodeIfPresent(String.self, forKey: .label)
        let decodedDisplay = try c.decodeIfPresent(String.self, forKey: .displayName)
        label = (decodedLabel?.isEmpty == false ? decodedLabel : decodedDisplay) ?? id
        backend = try c.decodeIfPresent(String.self, forKey: .backend)
        installed = try c.decodeIfPresent(Bool.self, forKey: .installed) ?? false
        ready = try c.decodeIfPresent(Bool.self, forKey: .ready) ?? installed
        authoritativeForCommit = try c.decodeIfPresent(Bool.self, forKey: .authoritativeForCommit)
        languages = try c.decodeIfPresent([String].self, forKey: .languages) ?? []
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(label, forKey: .label)
        try c.encodeIfPresent(backend, forKey: .backend)
        try c.encode(installed, forKey: .installed)
        try c.encode(ready, forKey: .ready)
        try c.encodeIfPresent(authoritativeForCommit, forKey: .authoritativeForCommit)
        try c.encode(languages, forKey: .languages)
    }

    var pickerLabel: String {
        Self.cleanEngineLabel(label)
    }

    static func cleanEngineLabel(_ raw: String) -> String {
        var s = raw
        if let paren = s.range(of: " (") {
            s = String(s[..<paren.lowerBound])
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

struct VoiceStackTtsEngine: Codable, Equatable, Identifiable {
    let id: String
    let label: String
    let protocolName: String?
    let defaultBaseURL: String?
    let voices: [String]
    let defaultVoice: String?
    let tones: [String]
    let defaultTone: String?
    let languages: [String]
    let defaultLanguage: String?
    let reachable: Bool

    enum CodingKeys: String, CodingKey {
        case id
        case label
        case displayName = "display_name"
        case protocolName = "protocol"
        case defaultBaseURL = "default_base_url"
        case voices
        case defaultVoice = "default_voice"
        case tones
        case defaultTone = "default_tone"
        case languages
        case defaultLanguage = "default_language"
        case reachable
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        let decodedLabel = try c.decodeIfPresent(String.self, forKey: .label)
        let decodedDisplay = try c.decodeIfPresent(String.self, forKey: .displayName)
        label = (decodedLabel?.isEmpty == false ? decodedLabel : decodedDisplay) ?? id
        protocolName = try c.decodeIfPresent(String.self, forKey: .protocolName)
        defaultBaseURL = try c.decodeIfPresent(String.self, forKey: .defaultBaseURL)
        voices = try c.decodeIfPresent([String].self, forKey: .voices) ?? []
        defaultVoice = try c.decodeIfPresent(String.self, forKey: .defaultVoice)
        tones = try c.decodeIfPresent([String].self, forKey: .tones) ?? []
        defaultTone = try c.decodeIfPresent(String.self, forKey: .defaultTone)
        languages = try c.decodeIfPresent([String].self, forKey: .languages) ?? []
        defaultLanguage = try c.decodeIfPresent(String.self, forKey: .defaultLanguage)
        reachable = try c.decodeIfPresent(Bool.self, forKey: .reachable) ?? false
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(label, forKey: .label)
        try c.encodeIfPresent(protocolName, forKey: .protocolName)
        try c.encodeIfPresent(defaultBaseURL, forKey: .defaultBaseURL)
        try c.encode(voices, forKey: .voices)
        try c.encodeIfPresent(defaultVoice, forKey: .defaultVoice)
        try c.encode(tones, forKey: .tones)
        try c.encodeIfPresent(defaultTone, forKey: .defaultTone)
        try c.encode(languages, forKey: .languages)
        try c.encodeIfPresent(defaultLanguage, forKey: .defaultLanguage)
        try c.encode(reachable, forKey: .reachable)
    }
}

struct VoiceStackInterruptionMode: Codable, Equatable, Identifiable {
    let id: String
    let label: String
    let description: String
    let allowMidSentenceInterjection: Bool
    let minPauseMs: Int
    let maxInterjectionWords: Int
    let triggerKinds: [String]

    enum CodingKeys: String, CodingKey {
        case id
        case label
        case description
        case allowMidSentenceInterjection = "allow_mid_sentence_interjection"
        case minPauseMs = "min_pause_ms"
        case maxInterjectionWords = "max_interjection_words"
        case triggerKinds = "trigger_kinds"
    }
}

struct VoiceStackActiveSelection: Codable, Equatable {
    var sttEngineId: String?
    var ttsEngineId: String?
    var ttsUrl: String?
    var ttsVoice: String?
    var ttsTone: String?
    var ttsLanguage: String?
    var aiInterruptionMode: String?
    var baseUrl: String?
    var model: String?

    enum CodingKeys: String, CodingKey {
        case sttEngineId = "stt_engine_id"
        case ttsEngineId = "tts_engine_id"
        case ttsUrl = "tts_url"
        case ttsVoice = "tts_voice"
        case ttsTone = "tts_tone"
        case ttsLanguage = "tts_language"
        case aiInterruptionMode = "ai_interruption_mode"
        case baseUrl = "base_url"
        case model
    }
}

struct VoiceStackSnapshot: Codable, Equatable {
    let ok: Bool
    let sttEngines: [VoiceStackSttEngine]
    let ttsEngines: [VoiceStackTtsEngine]
    let aiInterruptionModes: [VoiceStackInterruptionMode]
    let active: VoiceStackActiveSelection

    enum CodingKeys: String, CodingKey {
        case ok
        case sttEngines = "stt_engines"
        case ttsEngines = "tts_engines"
        case aiInterruptionModes = "ai_interruption_modes"
        case active
    }
}

// MARK: - Live Loopback Store (`GET` / `POST /api/voice-stack`)

@MainActor
final class VoiceStackStore: ObservableObject {
    @Published private(set) var snapshot: VoiceStackSnapshot?
    @Published private(set) var isLoading = false
    @Published private(set) var errorMessage: String?

    private let endpointURL: URL
    private let authTokenProvider: (() -> String?)?
    private let session: URLSession

    init(daemonBaseURL: URL? = nil, authTokenProvider: (() -> String?)? = nil) {
        let resolved = daemonBaseURL ?? ScreenLayerHostController.daemonURL()
        self.endpointURL = resolved.appendingPathComponent("api/voice-stack")
        self.authTokenProvider = authTokenProvider
        let cfg = URLSessionConfiguration.ephemeral
        cfg.connectionProxyDictionary = [:]
        cfg.timeoutIntervalForRequest = 2.0
        self.session = URLSession(configuration: cfg)
    }

    private func applyAuth(to req: inout URLRequest, fallbackToken: String? = nil) {
        let raw = authTokenProvider?() ?? fallbackToken
        if let token = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !token.isEmpty {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
    }

    func refresh(authToken: String? = nil) async {
        isLoading = true
        defer { isLoading = false }
        var req = URLRequest(url: endpointURL)
        req.httpMethod = "GET"
        applyAuth(to: &req, fallbackToken: authToken)
        do {
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                errorMessage = "Could not load voice options."
                return
            }
            snapshot = try JSONDecoder().decode(VoiceStackSnapshot.self, from: data)
            errorMessage = nil
        } catch {
            errorMessage = "Voice service is offline."
        }
    }

    func update(_ patch: [String: String], authToken: String? = nil) async {
        guard !patch.isEmpty,
              let body = try? JSONSerialization.data(withJSONObject: patch, options: [])
        else { return }
        var req = URLRequest(url: endpointURL)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyAuth(to: &req, fallbackToken: authToken)
        req.httpBody = body
        do {
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                errorMessage = "Could not save voice change."
                return
            }
            snapshot = try JSONDecoder().decode(VoiceStackSnapshot.self, from: data)
            errorMessage = nil
        } catch {
            errorMessage = "Voice service is offline."
        }
    }

    static func friendlyLanguageLabel(_ code: String) -> String {
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "Default" }
        if let localized = Locale.current.localizedString(forLanguageCode: trimmed) {
            return localized.prefix(1).uppercased() + localized.dropFirst()
        }
        return trimmed.uppercased()
    }

    static func friendlyVoiceLabel(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "Default" }
        if trimmed == "default" { return "Default" }
        return trimmed
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
            .split(whereSeparator: \.isWhitespace)
            .map { $0.prefix(1).uppercased() + $0.dropFirst() }
            .joined(separator: " ")
    }
}

// MARK: - Native Swift Settings Section (100% `ScreenLookDropdown`)

struct VoiceStackSettingsSection: View {
    @ObservedObject var state: AppState
    @StateObject private var store = VoiceStackStore()

    private var daemonAuthToken: String? {
        state.brain.ownerToken(for: ScreenLayerHostController.daemonURL())
    }

    private var activeSnapshot: VoiceStackSnapshot? { store.snapshot }

    private var selectedTtsEngine: VoiceStackTtsEngine? {
        guard let snap = activeSnapshot else { return nil }
        if let id = snap.active.ttsEngineId,
           let match = snap.ttsEngines.first(where: { $0.id == id }) {
            return match
        }
        return snap.ttsEngines.first
    }

    private var selectedInterruptionMode: VoiceStackInterruptionMode? {
        guard let snap = activeSnapshot else { return nil }
        if let id = snap.active.aiInterruptionMode,
           let match = snap.aiInterruptionModes.first(where: { $0.id == id }) {
            return match
        }
        return snap.aiInterruptionModes.first
    }

    var body: some View {
        SettingsSection(title: "Voice & Ears Stack") {
            if let snap = activeSnapshot {
                let sttOptions: [ScreenLookDropdownOption<String>] = snap.sttEngines.map { eng in
                    ScreenLookDropdownOption(
                        value: eng.id,
                        label: eng.pickerLabel,
                        subtitle: eng.ready ? "Ready on this Mac" : (eng.installed ? "Installed" : "Not downloaded yet"),
                        statusDotColor: eng.ready ? P.landed : P.ink3
                    )
                }

                let ttsOptions: [ScreenLookDropdownOption<String>] = snap.ttsEngines.map { eng in
                    ScreenLookDropdownOption(
                        value: eng.id,
                        label: eng.label,
                        subtitle: eng.reachable ? "Ready" : "Starts automatically when needed",
                        statusDotColor: eng.reachable ? P.landed : P.ink3
                    )
                }

                let voices = selectedTtsEngine?.voices ?? []
                let voiceOptions: [ScreenLookDropdownOption<String>] = voices.isEmpty
                    ? [ScreenLookDropdownOption(value: "default", label: "System default", symbol: "waveform")]
                    : voices.map { v in
                        ScreenLookDropdownOption(
                            value: v,
                            label: VoiceStackStore.friendlyVoiceLabel(v),
                            symbol: "waveform"
                        )
                    }

                let languages = selectedTtsEngine?.languages ?? []
                let languageOptions: [ScreenLookDropdownOption<String>] = languages.isEmpty
                    ? [ScreenLookDropdownOption(value: "en", label: "English", symbol: "globe")]
                    : languages.map { code in
                        ScreenLookDropdownOption(
                            value: code,
                            label: VoiceStackStore.friendlyLanguageLabel(code),
                            symbol: "globe"
                        )
                    }

                let interruptionOptions: [ScreenLookDropdownOption<String>] = snap.aiInterruptionModes.map { mode in
                    ScreenLookDropdownOption(
                        value: mode.id,
                        label: mode.label,
                        subtitle: mode.description,
                        symbol: mode.allowMidSentenceInterjection ? "bubble.left.and.bubble.right" : "hand.raised"
                    )
                }

                ScreenLookSettingsRow(title: "Ears (speech recognition)") {
                    ScreenLookDropdown(
                        selection: Binding(
                            get: { snap.active.sttEngineId ?? snap.sttEngines.first?.id ?? "" },
                            set: { picked in
                                Task { await store.update(["stt_engine_id": picked], authToken: daemonAuthToken) }
                            }
                        ),
                        options: sttOptions,
                        placeholder: "Choose ears",
                        minWidth: 184,
                        maxWidth: 256,
                        popoverMinWidth: 270,
                        accessibilityLabel: "Ears (speech recognition)"
                    )
                }

                ScreenLookSettingsRow(title: "Voice (speech engine)") {
                    ScreenLookDropdown(
                        selection: Binding(
                            get: { snap.active.ttsEngineId ?? snap.ttsEngines.first?.id ?? "" },
                            set: { picked in
                                Task {
                                    await store.update(["tts_engine_id": picked], authToken: daemonAuthToken)
                                    if let nextVoice = store.snapshot?.active.ttsVoice {
                                        state.voiceName = nextVoice
                                    }
                                }
                            }
                        ),
                        options: ttsOptions,
                        placeholder: "Choose voice engine",
                        minWidth: 184,
                        maxWidth: 256,
                        popoverMinWidth: 270,
                        accessibilityLabel: "Voice (speech engine)"
                    )
                }

                ScreenLookSettingsRow(title: "Speaker voice") {
                    ScreenLookDropdown(
                        selection: Binding(
                            get: {
                                let current = snap.active.ttsVoice ?? ""
                                if voiceOptions.contains(where: { $0.value == current }) {
                                    return current
                                }
                                return voiceOptions.first?.value ?? "default"
                            },
                            set: { picked in
                                state.voiceName = picked
                                Task { await store.update(["tts_voice": picked], authToken: daemonAuthToken) }
                            }
                        ),
                        options: voiceOptions,
                        placeholder: "System default",
                        minWidth: 164,
                        maxWidth: 236,
                        accessibilityLabel: "Speaker voice"
                    )
                }

                ScreenLookSettingsRow(title: "Language") {
                    ScreenLookDropdown(
                        selection: Binding(
                            get: {
                                let current = snap.active.ttsLanguage ?? ""
                                if languageOptions.contains(where: { $0.value == current }) {
                                    return current
                                }
                                return languageOptions.first?.value ?? "en"
                            },
                            set: { picked in
                                Task { await store.update(["tts_language": picked], authToken: daemonAuthToken) }
                            }
                        ),
                        options: languageOptions,
                        placeholder: "English",
                        minWidth: 164,
                        maxWidth: 236,
                        accessibilityLabel: "Language"
                    )
                }

                ScreenLookSettingsRow(
                    title: "When AI can interrupt you",
                    subtitle: selectedInterruptionMode?.description
                ) {
                    ScreenLookDropdown(
                        selection: Binding(
                            get: { snap.active.aiInterruptionMode ?? snap.aiInterruptionModes.first?.id ?? "" },
                            set: { picked in
                                Task { await store.update(["ai_interruption_mode": picked], authToken: daemonAuthToken) }
                            }
                        ),
                        options: interruptionOptions,
                        placeholder: "Choose mode",
                        minWidth: 196,
                        maxWidth: 264,
                        popoverMinWidth: 300,
                        accessibilityLabel: "When AI can interrupt you"
                    )
                }
            } else {
                ScreenLookSettingsRow(
                    title: store.errorMessage ?? "Loading voice options…",
                    subtitle: store.errorMessage == nil ? nil : "Make sure xdive is running to change ears, voice, or interruption mode."
                ) {
                    if store.isLoading {
                        ProgressView().controlSize(.small)
                    } else {
                        ScreenLookTactileButton(title: "Retry", variant: .secondary) {
                            Task { await store.refresh(authToken: daemonAuthToken) }
                        }
                    }
                }
            }
        }
        .task { await store.refresh(authToken: daemonAuthToken) }
    }
}
