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

struct VoiceStackVoiceEngine: Codable, Equatable, Identifiable {
    let id: String
    let label: String
    let wireDialect: String?
    let billingTier: String?
    let baseURL: String?
    let model: String?
    /// What it still needs before it can run here; nil when it can.
    let missing: String?

    enum CodingKeys: String, CodingKey {
        case id
        case missing
        case label
        case displayName = "display_name"
        case wireDialect = "wire_dialect"
        case billingTier = "billing_tier"
        case baseURL = "base_url"
        case model
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        let decodedLabel = try c.decodeIfPresent(String.self, forKey: .label)
        let decodedDisplay = try c.decodeIfPresent(String.self, forKey: .displayName)
        label = (decodedLabel?.isEmpty == false ? decodedLabel : decodedDisplay) ?? id
        wireDialect = try c.decodeIfPresent(String.self, forKey: .wireDialect)
        billingTier = try c.decodeIfPresent(String.self, forKey: .billingTier)
        baseURL = try c.decodeIfPresent(String.self, forKey: .baseURL)
        model = try c.decodeIfPresent(String.self, forKey: .model)
        missing = try c.decodeIfPresent(String.self, forKey: .missing)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(label, forKey: .label)
        try c.encodeIfPresent(wireDialect, forKey: .wireDialect)
        try c.encodeIfPresent(billingTier, forKey: .billingTier)
        try c.encodeIfPresent(baseURL, forKey: .baseURL)
        try c.encodeIfPresent(model, forKey: .model)
        try c.encodeIfPresent(missing, forKey: .missing)
    }

    var pickerLabel: String {
        VoiceStackSttEngine.cleanEngineLabel(label)
    }
}

struct VoiceStackActiveSelection: Codable, Equatable {
    var voiceEngineId: String?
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
        case voiceEngineId = "voice_engine_id"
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
    let voiceEngines: [VoiceStackVoiceEngine]
    let sttEngines: [VoiceStackSttEngine]
    let ttsEngines: [VoiceStackTtsEngine]
    let aiInterruptionModes: [VoiceStackInterruptionMode]
    let active: VoiceStackActiveSelection

    enum CodingKeys: String, CodingKey {
        case ok
        case voiceEngines = "voice_engines"
        case sttEngines = "stt_engines"
        case ttsEngines = "tts_engines"
        case aiInterruptionModes = "ai_interruption_modes"
        case active
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.decode(Bool.self, forKey: .ok)
        voiceEngines = try c.decodeIfPresent([VoiceStackVoiceEngine].self, forKey: .voiceEngines) ?? []
        sttEngines = try c.decodeIfPresent([VoiceStackSttEngine].self, forKey: .sttEngines) ?? []
        ttsEngines = try c.decodeIfPresent([VoiceStackTtsEngine].self, forKey: .ttsEngines) ?? []
        aiInterruptionModes = try c.decodeIfPresent([VoiceStackInterruptionMode].self, forKey: .aiInterruptionModes) ?? []
        active = try c.decode(VoiceStackActiveSelection.self, forKey: .active)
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

    func registerCustomEngine(
        kind: String,
        id: String,
        label: String,
        baseURL: String,
        model: String,
        select: Bool = true,
        authToken: String? = nil
    ) async -> Bool {
        var payload: [String: Any] = [
            "kind": kind,
            "id": id.trimmingCharacters(in: .whitespacesAndNewlines),
            "label": label.trimmingCharacters(in: .whitespacesAndNewlines),
            "select": select,
        ]
        let cleanURL = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanURL.isEmpty { payload["base_url"] = cleanURL }
        if !cleanModel.isEmpty { payload["model"] = cleanModel }
        guard let body = try? JSONSerialization.data(withJSONObject: payload, options: []) else { return false }
        var req = URLRequest(url: endpointURL.appendingPathComponent("register"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyAuth(to: &req, fallbackToken: authToken)
        req.httpBody = body
        do {
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                errorMessage = "Could not register custom engine."
                return false
            }
            snapshot = try JSONDecoder().decode(VoiceStackSnapshot.self, from: data)
            errorMessage = nil
            return true
        } catch {
            errorMessage = "Voice service is offline."
            return false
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
        // `record:voice:kokoro-af_heart` is a record address: people see only the voice, "Heart".
        let name = (trimmed.split(separator: ":").last.map(String.init) ?? trimmed)
            .replacingOccurrences(of: #"^kokoro-[a-z]{2}_"#, with: "", options: .regularExpression)
        return name
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
            .split(whereSeparator: \.isWhitespace)
            .map { $0.prefix(1).uppercased() + $0.dropFirst() }
            .joined(separator: " ")
    }
}

// MARK: - Native Swift Settings Section (100% `ScreenLookDropdown`)

struct VoiceStackSettingsSection: View {
    @ObservedWhileSeen var state: AppState
    @StateObject private var store = VoiceStackStore()
    @ViewState private var showAddCustomEngine = false
    @ViewState private var customKind = "voice_engine"
    @ViewState private var customID = ""
    @ViewState private var customLabel = ""
    @ViewState private var customBaseURL = ""
    @ViewState private var customModel = ""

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

    /// Engines that can run come first; the others say what they need and cannot be picked.
    static func engineOptions(
        _ engines: [(id: String, label: String, ready: String, missing: String?)]
    ) -> [ScreenLookDropdownOption<String>] {
        let usable = engines.filter { $0.missing == nil }, others = engines.filter { $0.missing != nil }
        return (usable + others).map { eng in
            ScreenLookDropdownOption(
                value: eng.id,
                label: eng.label,
                subtitle: eng.missing ?? eng.ready,
                statusDotColor: eng.missing == nil ? P.landed : P.ink3,
                isDividerBefore: !usable.isEmpty && eng.id == others.first?.id,
                isEnabled: eng.missing == nil
            )
        }
    }

    var body: some View {
        SettingsSection(title: "Voice & Ears Stack") {
            if let snap = activeSnapshot {
                let voiceEngineOptions = Self.engineOptions(snap.voiceEngines.map {
                    ($0.id, $0.pickerLabel, $0.billingTier == "paid" ? "Cloud, paid" : "Ready on this Mac", $0.missing)
                })
                let sttOptions = Self.engineOptions(snap.sttEngines.map {
                    ($0.id, $0.pickerLabel, "Ready on this Mac", $0.ready ? nil : ($0.installed ? "Not ready" : "Not downloaded"))
                })
                let ttsOptions = Self.engineOptions(snap.ttsEngines.map {
                    ($0.id, $0.label, "Ready", $0.reachable ? nil : "Its server is not running")
                })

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

                if !voiceEngineOptions.isEmpty {
                    ScreenLookSettingsRow(title: "Live voice engine") {
                        ScreenLookDropdown(
                            selection: Binding(
                                get: { snap.active.voiceEngineId ?? snap.voiceEngines.first?.id ?? "" },
                                set: { picked in
                                    Task { await store.update(["voice_engine_id": picked], authToken: daemonAuthToken) }
                                }
                            ),
                            options: voiceEngineOptions,
                            placeholder: "Choose voice engine",
                            minWidth: 184,
                            maxWidth: 256,
                            popoverMinWidth: 270,
                            accessibilityLabel: "Live voice engine"
                        )
                    }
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

                ScreenLookSettingsRow(
                    title: "Custom engine",
                    subtitle: "Add any local or OpenAI-compatible voice, TTS, or STT engine into JSON"
                ) {
                    ScreenLookTactileButton(
                        title: showAddCustomEngine ? "Cancel" : "Add engine",
                        variant: .secondary
                    ) {
                        showAddCustomEngine.toggle()
                    }
                }

                if showAddCustomEngine {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            ScreenLookDropdown(
                                selection: $customKind,
                                options: [
                                    ScreenLookDropdownOption(value: "voice_engine", label: "Live voice engine"),
                                    ScreenLookDropdownOption(value: "tts", label: "Voice output (TTS)"),
                                    ScreenLookDropdownOption(value: "stt", label: "Speech recognition (STT)"),
                                ],
                                placeholder: "Type",
                                minWidth: 156,
                                maxWidth: 190
                            )
                            TextField("Engine ID (e.g. my-local-llm)", text: $customID)
                                .textFieldStyle(.roundedBorder)
                        }
                        HStack(spacing: 8) {
                            TextField("Label", text: $customLabel)
                                .textFieldStyle(.roundedBorder)
                            TextField("Base URL (optional, e.g. http://127.0.0.1:11434/v1)", text: $customBaseURL)
                                .textFieldStyle(.roundedBorder)
                        }
                        HStack(spacing: 8) {
                            TextField("Model ID (optional)", text: $customModel)
                                .textFieldStyle(.roundedBorder)
                            ScreenLookTactileButton(title: "Save & use", variant: .primary) {
                                let id = customID.trimmingCharacters(in: .whitespacesAndNewlines)
                                guard !id.isEmpty else { return }
                                let lbl = customLabel.trimmingCharacters(in: .whitespacesAndNewlines)
                                Task {
                                    let ok = await store.registerCustomEngine(
                                        kind: customKind,
                                        id: id,
                                        label: lbl.isEmpty ? id : lbl,
                                        baseURL: customBaseURL,
                                        model: customModel,
                                        select: true,
                                        authToken: daemonAuthToken
                                    )
                                    if ok {
                                        customID = ""
                                        customLabel = ""
                                        customBaseURL = ""
                                        customModel = ""
                                        showAddCustomEngine = false
                                    }
                                }
                            }
                        }
                    }
                    .padding(.vertical, 6)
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
