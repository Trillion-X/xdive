import Foundation
import ScreenLookMacChrome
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
    var thinksWith: ThinksWith.Picked?

    enum CodingKeys: String, CodingKey {
        case voiceEngineId = "voice_engine_id"
        case sttEngineId = "stt_engine_id"
        case ttsEngineId = "tts_engine_id"
        case ttsUrl = "tts_url"
        case ttsVoice = "tts_voice"
        case ttsTone = "tts_tone"
        case ttsLanguage = "tts_language"
        case aiInterruptionMode = "ai_interruption_mode"
        case thinksWith = "thinks_with"
    }
}

struct VoiceStackSnapshot: Codable, Equatable {
    let ok: Bool
    let voiceEngines: [VoiceStackVoiceEngine]
    let sttEngines: [VoiceStackSttEngine]
    let ttsEngines: [VoiceStackTtsEngine]
    let aiInterruptionModes: [VoiceStackInterruptionMode]
    let active: VoiceStackActiveSelection
    /// What goes somewhere with what is picked now, and to whom.
    let goesTo: Disclosure.GoesTo?

    enum CodingKeys: String, CodingKey {
        case ok
        case goesTo = "goes_to"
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
        goesTo = try c.decodeIfPresent(Disclosure.GoesTo.self, forKey: .goesTo)
    }
}

// MARK: - Live Loopback Store (`GET` / `POST /api/voice-stack`)

@MainActor
final class VoiceStackStore: ObservableObject {
    @Published private(set) var snapshot: VoiceStackSnapshot? {
        didSet { if let now = snapshot?.active.thinksWith { thinkers?.active = now } }
    }
    @Published private(set) var thinkers: ThinksWith?
    @Published private(set) var isLoading = false
    @Published var errorMessage: String?
    private var lastPick: Task<Bool, Never>?

    /// Shows the service that it is the person's own app that asks.
    var authToken: () -> String? = { nil }
    private let endpointURL: URL
    private let session: URLSession

    /// `thinkers`: a made-up list, for tests and pictures.
    init(daemonBaseURL: URL? = nil, thinkers: ThinksWith? = nil) {
        endpointURL = (daemonBaseURL ?? ScreenLayerHostController.daemonURL()).appendingPathComponent("api/voice-stack")
        self.thinkers = thinkers
        let cfg = URLSessionConfiguration.ephemeral
        cfg.connectionProxyDictionary = [:]
        // The service itself waits up to 5 seconds for a company.
        cfg.timeoutIntervalForRequest = 8
        session = URLSession(configuration: cfg)
    }

    private struct Refusal: Decodable { var error: String? }

    /// Asks the service. When it can't do something, its own words say why.
    private func ask<Answer: Decodable>(_ path: String = "", _ body: [String: Any?]? = nil) async -> Answer? {
        var request = URLRequest(url: path.isEmpty ? endpointURL : endpointURL.appendingPathComponent(path))
        if let token = authToken()?.trimmingCharacters(in: .whitespacesAndNewlines), !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        if let body {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try? JSONSerialization.data(withJSONObject: body.mapValues { $0 ?? NSNull() })
        }
        guard let (data, response) = try? await session.data(for: request) else {
            errorMessage = AppState.noService
            return nil
        }
        guard (response as? HTTPURLResponse)?.statusCode == 200, let answer = try? JSONDecoder().decode(Answer.self, from: data) else {
            errorMessage = (try? JSONDecoder().decode(Refusal.self, from: data))?.error ?? "That didn't work. Try again."
            return nil
        }
        errorMessage = nil
        return answer
    }

    func refresh() async {
        isLoading = true
        defer { isLoading = false }
        if let now: VoiceStackSnapshot = await ask() { snapshot = now }
    }

    func refreshThinkers() async {
        if let now: ThinksWith = await ask("thinks-with") { thinkers = now }
    }

    /// Nil goes back to what the service does by itself. False: nothing changed, and `errorMessage` says why.
    @discardableResult
    func update(_ patch: [String: String?]) async -> Bool {
        // One after the other, so the pick they made last is the one that counts.
        let before = lastPick
        let pick = Task { () -> Bool in
            _ = await before?.value
            guard let now: VoiceStackSnapshot = await ask("", patch) else { return false }
            snapshot = now
            return true
        }
        lastPick = pick
        return await pick.value
    }

    func registerCustomEngine(kind: String, id: String, label: String, baseURL: String, model: String) async -> Bool {
        let said = ["base_url": baseURL, "model": model].mapValues { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.value.isEmpty }
        return await register(["kind": kind, "id": id, "label": label, "select": true].merging(said) { $1 })
    }

    /// Its id, or nil when the service or the Keychain doesn't take it, and `errorMessage` says which.
    func addServer(name: String, address: String, key: String = "", keep: (String, String) -> Bool = { KeychainStore.save($0, account: $1) }) async -> String? {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines), address = address.trimmingCharacters(in: .whitespacesAndNewlines)
        // Its key goes by the id, so no two servers ever have the same one, also when they share a name.
        let id = "own-" + name.lowercased().map { $0.isLetter || $0.isNumber ? String($0) : "-" }.joined() + "-" + UUID().uuidString.prefix(8).lowercased()
        guard await register(["kind": "maker", "id": id, "label": name, "base_url": address, "has_key": !key.isEmpty]) else { return nil }
        // Without its key it would never answer, so it goes again. When it can't, it stands in the list, and there it can be removed.
        guard key.isEmpty || keep(key, BrainLaunch.keyAccount(ofServer: id)) else {
            let isGone = await removeServer(id)
            await refreshThinkers()
            errorMessage = isGone ? "Your Keychain didn't take the key. Try again." : "Your Keychain didn't take the key of \(name). Remove it below, then add it again."
            return nil
        }
        await refreshThinkers()
        return id
    }

    /// One that was turned off in an earlier version is asked again.
    func turnOn(_ server: ThinksWith.Own) async {
        let row: [String: Any] = ["kind": "maker", "id": server.id, "label": server.label, "base_url": server.base_url, "has_key": server.has_key == true]
        if await register(row) { await refreshThinkers() }
    }

    func removeServer(_ id: String) async -> Bool {
        guard await register(["kind": "maker", "id": id, "remove": true]) else { return false }
        await refreshThinkers()
        return true
    }

    private func register(_ row: [String: Any]) async -> Bool {
        guard let now: VoiceStackSnapshot = await ask("register", row) else { return false }
        snapshot = now
        return true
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
    @ViewState private var isAdding = false
    @ViewState private var kind = "tts"
    @ViewState private var name = ""
    @ViewState private var address = ""
    @ViewState private var model = ""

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
        SettingsSection(title: "Voice") {
            if let snap = activeSnapshot, store.errorMessage != AppState.noService || isAdding {
                if let problem = store.errorMessage, !isAdding {
                    NoticeLine(problem, symbol: "exclamationmark.triangle", isProblem: true) { store.errorMessage = nil }
                        .padding(.horizontal, SettingsMetrics.rowHorizontalPadding)
                }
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
                    SettingsRow(title: "When you talk live") {
                        ScreenLookDropdown(
                            selection: Binding(
                                get: { snap.active.voiceEngineId ?? snap.voiceEngines.first?.id ?? "" },
                                set: { picked in
                                    Task {
                                        if await store.update(["voice_engine_id": picked]), let recipients = store.snapshot?.goesTo {
                                            state.liveVoiceChanged(goesTo: recipients)
                                        }
                                    }
                                }
                            ),
                            options: voiceEngineOptions,
                            placeholder: "Choose voice engine",
                            minWidth: 184,
                            maxWidth: 256,
                            popoverMinWidth: 270,
                            accessibilityLabel: "When you talk live"
                        )
                    }
                }

                SettingsRow(title: "How xdive hears you") {
                    ScreenLookDropdown(
                        selection: Binding(
                            get: { snap.active.sttEngineId ?? snap.sttEngines.first?.id ?? "" },
                            set: { picked in
                                Task { await store.update(["stt_engine_id": picked]) }
                            }
                        ),
                        options: sttOptions,
                        placeholder: "Choose speech recognition",
                        minWidth: 184,
                        maxWidth: 256,
                        popoverMinWidth: 270,
                        accessibilityLabel: "How xdive hears you"
                    )
                }

                SettingsRow(title: "How your AIs sound") {
                    ScreenLookDropdown(
                        selection: Binding(
                            get: { snap.active.ttsEngineId ?? snap.ttsEngines.first?.id ?? "" },
                            set: { picked in
                                Task {
                                    if await store.update(["tts_engine_id": picked]), let nextVoice = store.snapshot?.active.ttsVoice {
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
                        accessibilityLabel: "How your AIs sound"
                    )
                }

                SettingsRow(title: "Speaker voice") {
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
                                Task { if await store.update(["tts_voice": picked]) { state.voiceName = picked } }
                            }
                        ),
                        options: voiceOptions,
                        placeholder: "System default",
                        minWidth: 164,
                        maxWidth: 236,
                        accessibilityLabel: "Speaker voice"
                    )
                }

                SettingsRow(title: "Language") {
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
                                Task { await store.update(["tts_language": picked]) }
                            }
                        ),
                        options: languageOptions,
                        placeholder: "English",
                        minWidth: 164,
                        maxWidth: 236,
                        accessibilityLabel: "Language"
                    )
                }

                SettingsRow(
                    title: "When AI can interrupt you",
                    subtitle: selectedInterruptionMode?.description
                ) {
                    ScreenLookDropdown(
                        selection: Binding(
                            get: { snap.active.aiInterruptionMode ?? snap.aiInterruptionModes.first?.id ?? "" },
                            set: { picked in
                                Task { await store.update(["ai_interruption_mode": picked]) }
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

                if isAdding {
                    SettingsAddForm(canAdd: canAdd, problem: store.errorMessage, cancel: { isAdding = false }, add: addEngine) {
                        HStack(spacing: 8) {
                            ScreenLookSegmentedControl(selection: $kind, options: [("tts", "Speaking"), ("stt", "Hearing")], accessibilityLabel: "It is for")
                                .frame(width: 176)
                            ScreenLookTextField(placeholder: "Name (e.g. Studio voice)", text: $name)
                        }
                        HStack(spacing: 8) {
                            ScreenLookTextField(placeholder: "Address (e.g. http://127.0.0.1:8183/v1)", text: $address, onSubmit: addEngine)
                            ScreenLookTextField(placeholder: "Model (optional)", text: $model, onSubmit: addEngine).frame(width: 136)
                        }
                    }
                } else {
                    SettingsRow(title: "Your own engine") {
                        ScreenLookTactileButton(title: "Add engine", variant: .secondary) { isAdding = true }
                    }
                }
            } else {
                SettingsRow(title: store.errorMessage ?? "Loading voice options…") {
                    if store.isLoading {
                        WaitRing()
                    } else {
                        ScreenLookTactileButton(title: "Try again", variant: .secondary) {
                            Task { await store.refresh() }
                        }
                    }
                }
            }
        }
        .task {
            store.authToken = { [weak state] in state?.brain.ownerToken(for: ScreenLayerHostController.daemonURL()) }
            await store.refresh()
        }
    }

    private var canAdd: Bool { ![name, address].contains { $0.trimmingCharacters(in: .whitespaces).isEmpty } }

    private func addEngine() {
        guard canAdd else { return }
        let label = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let id = "own-" + label.lowercased().map { $0.isLetter || $0.isNumber ? String($0) : "-" }.joined()
        Task {
            guard await store.registerCustomEngine(kind: kind, id: id, label: label, baseURL: address, model: model) else { return }
            (isAdding, name, address, model) = (false, "", "", "")
        }
    }
}
