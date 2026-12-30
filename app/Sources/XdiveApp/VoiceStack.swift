import Foundation
import ScreenLookMacChrome
import SwiftUI
import XdiveClient
import XdiveCore

/// Somebody who can hear, speak or talk live, as the service lists them (`GET /api/voice-stack`).
struct VoiceEngine: Decodable, Equatable, Identifiable {
    /// What xdive can fetch for it.
    struct Download: Decodable, Equatable {
        var model: String
        var gives: String
        var bytes: Int64

        var group: String { "\(model):\(gives)" }
    }

    var id: String
    var label: String
    /// Who gets what it hears or says; nil when it stays on this Mac.
    var company: String?
    var missing: String?
    var download: Download?
    var is_own: Bool?
    var default_base_url: String?
    var billing_tier: String?
    var voices: [String]?
    var voice_names: [String: String?]?
    var base_url: String?
    var wire_dialect: String?
    var model: String?
    var transport_adapter_id: String?

    /// What people call it: "Pokka Mini", not "Pokka Mini (162MB Apache-2.0 Streaming TTS)".
    var name: String { label.range(of: " (").map { String(label[..<$0.lowerBound]) }.flatMap { $0.isEmpty ? nil : $0 } ?? label }

    /// Why it can't do it now.
    var lacks: String? {
        missing.map { missing in download.map { "\($0.bytes.formatted(.byteCount(style: .file))) to download" } ?? missing }
    }

    /// "Isn't running" about Kokoro: "Kokoro isn't running."
    static func sentence(_ name: String, _ missing: String) -> String { "\(name) \(missing.prefix(1).lowercased())\(missing.dropFirst())." }

    /// Who can do it now, then who can be downloaded, then who can't.
    static func options(_ engines: [VoiceEngine], canDownload: Bool = true) -> [ScreenLookDropdownOption<String>] {
        // Two that are called the same keep what tells them apart.
        let called = Dictionary(grouping: engines, by: \.name)
        let kinds = Dictionary(grouping: engines) { $0.missing == nil ? 0 : $0.download != nil ? 1 : 2 }
        return kinds.sorted { $0.key < $1.key }.enumerated().flatMap { place, kind in
            kind.value.enumerated().map { row, engine in
                ScreenLookDropdownOption(
                    value: engine.id,
                    label: called[engine.name]?.count == 1 ? engine.name : engine.label,
                    subtitle: engine.lacks ?? (engine.billing_tier == "paid" ? "On the internet, costs money" : nil),
                    isDividerBefore: place > 0 && row == 0,
                    isEnabled: kind.key == 0 || (kind.key == 1 && canDownload)
                )
            }
        }
    }

    /// Its voices, by the names the service has for them.
    var voiceOptions: [ScreenLookDropdownOption<String>] {
        (voices ?? []).map { voice in
            let name = (voice_names?[voice] ?? nil).map(ScreenLookLabels.cleanVoiceLabel)
            return ScreenLookDropdownOption(value: voice, label: name ?? VoiceStackStore.friendlyVoiceLabel(voice), symbol: "waveform")
        }
    }
}

/// Hearing or speaking, by the name the service has for it.
enum VoicePart: String {
    case hearing = "stt", speaking = "tts", live = "voice"

    var title: String {
        switch self {
        case .hearing: "How xdive hears you"
        case .speaking: "How your AIs sound"
        case .live: "When you talk live"
        }
    }

    var pick: String { rawValue + "_engine_id" }
}

struct VoiceStackSnapshot: Decodable, Equatable {
    struct InterruptionMode: Decodable, Equatable {
        var id: String
        var label: String
        var description: String?
        var allow_mid_sentence_interjection: Bool?
    }
    struct Active: Decodable, Equatable {
        var voice_engine_id, stt_engine_id, tts_engine_id, tts_voice, ai_interruption_mode: String?
        /// Why it isn't the picked one who hears, or why it's nobody.
        var hears_why: String?
        var thinks_with: ThinksWith.Picked?
    }

    struct ExternalChange: Decodable, Equatable {
        var mark: String?
        var by: String
        var parts: [String]
        var places: [String: String]?
        var text: String
        var details: [String]?
    }

    var generation: Int?
    var voice_engines, stt_engines, tts_engines: [VoiceEngine]?
    var ai_interruption_modes: [InterruptionMode]?
    var active: Active
    /// What goes somewhere with what is picked now, and to whom.
    var goes_to: Disclosure.GoesTo?
    /// An unanswered change made by an AI or another app on this Mac.
    var changed_by_other: ExternalChange?
    /// Keychain accounts of removed servers whose keys the service just forgot.
    var forgotten_keys: [String]?

    func engines(_ part: VoicePart) -> [VoiceEngine] {
        switch part {
        case .hearing: stt_engines ?? []
        case .speaking: tts_engines ?? []
        case .live: voice_engines ?? []
        }
    }
    func engine(_ part: VoicePart, _ id: String?) -> VoiceEngine? { engines(part).first { $0.id == id } }
    func picked(_ part: VoicePart) -> String? {
        switch part {
        case .hearing: active.stt_engine_id
        case .speaking: active.tts_engine_id
        case .live: active.voice_engine_id
        }
    }

    /// The voices of the engine that is picked now. Nil when it isn't on the list.
    var voices: [VoiceChoice]? {
        engine(.speaking, picked(.speaking))?.voiceOptions.map { VoiceChoice(id: $0.value, label: $0.label, default: $0.value == active.tts_voice, engine: picked(.speaking)) }
    }

    struct LiveConnection: Equatable {
        var id, address, wire_dialect, model, transport_adapter_id: String?
    }

    /// Everything about the picked live engine that a session connects with.
    var liveConnection: LiveConnection {
        let id = picked(.live)
        let row = engine(.live, id)
        return LiveConnection(
            id: id,
            address: row?.base_url ?? row?.default_base_url,
            wire_dialect: row?.wire_dialect,
            model: row?.model,
            transport_adapter_id: row?.transport_adapter_id
        )
    }

    /// Why the picked one can't do it; nil when it can.
    func trouble(_ part: VoicePart) -> String? {
        if part == .hearing, let why = active.hears_why, !why.isEmpty { return why }
        guard let pick = picked(part) else { return nil }
        guard let engine = engine(part, pick) else { return "Its server is gone. Pick another one." }
        return engine.missing.map { VoiceEngine.sentence(engine.name, $0) }
    }
}

/// What the service says about who hears, speaks and thinks, and what the person changes about it.
@MainActor
final class VoiceStackStore: ObservableObject {
    @Published private(set) var snapshot: VoiceStackSnapshot? {
        didSet {
            if let now = snapshot?.active.thinks_with { thinkers?.active = now }
            if let oldValue, let snapshot, oldValue.active.thinks_with != snapshot.active.thinks_with { onThinker?() }
            if let now = snapshot, let goesTo = now.goes_to {
                if let oldValue, oldValue.liveConnection != now.liveConnection, let onLiveChange {
                    onLiveChange(goesTo)
                } else {
                    onGoesTo(goesTo)
                }
            }
            if let voices = snapshot?.voices { onVoices?(voices) }
            onChangedByOther?(snapshot?.changed_by_other)
        }
    }
    @Published private(set) var thinkers: ThinksWith?
    @Published private(set) var errorMessage: String?

    /// Shows the service that it is the person's own app that asks.
    var ownerConnection: (URL) -> (url: URL, token: String)? = { _ in nil }
    /// Told after every answer: whatever changes here can change who gets something.
    var onGoesTo: (Disclosure.GoesTo) -> Void = { _ in }
    var onLiveChange: ((Disclosure.GoesTo) -> Void)?
    var onChangedByOther: ((VoiceStackSnapshot.ExternalChange?) -> Void)?
    /// Told the voices of the engine that is picked now.
    var onVoices: (([VoiceChoice]) -> Void)?
    /// Somebody else answers for xdive now.
    var onThinker: (() -> Void)?
    var onForgottenKeys: ([String]) -> Void = { _ in }
    private var lastChange: Task<String?, Never>?
    private var revision = 0
    private var minGeneration: Int?
    private let serviceBaseURL: URL?
    private let session: URLSession

    /// `thinkers`: a made-up list, for tests and pictures.
    init(serviceBaseURL: URL? = nil, thinkers: ThinksWith? = nil) {
        self.serviceBaseURL = serviceBaseURL
        self.thinkers = thinkers
        let cfg = URLSessionConfiguration.ephemeral
        cfg.connectionProxyDictionary = [:]
        cfg.timeoutIntervalForRequest = 40
        session = URLSession(configuration: cfg)
    }

    private struct Refusal: Decodable { var error: String? }

    /// Asks the service. When it can't do something, its own words say why.
    private func askStatus<Answer: Decodable>(_ path: String = "", _ body: [String: Any?]? = nil) async -> (status: Int, value: Answer?) {
        let base = serviceBaseURL ?? ScreenLayerHostController.serviceURL()
        let own = ownerConnection(base)
        let endpointURL = (own?.url ?? base).appendingPathComponent("api/voice-stack")
        var request = URLRequest(url: path.isEmpty ? endpointURL : endpointURL.appendingPathComponent(path))
        // The service waits up to 5 seconds for a company, and up to 25 for a server it tries.
        request.timeoutInterval = path == "register" ? 40 : 8
        if let token = own?.token.trimmingCharacters(in: .whitespacesAndNewlines), !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        if let body {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try? JSONSerialization.data(withJSONObject: body.mapValues { $0 ?? NSNull() })
        }
        guard let (data, response) = try? await session.data(for: request) else {
            errorMessage = AppState.noService
            return (0, nil)
        }
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        let decoded = try? JSONDecoder().decode(Answer.self, from: data)
        if code == 200, let answer = decoded {
            errorMessage = nil
            return (code, answer)
        }
        errorMessage = (try? JSONDecoder().decode(Refusal.self, from: data))?.error ?? "That didn't work. Try again."
        return (code, code == 409 ? decoded : nil)
    }

    private func ask<Answer: Decodable>(_ path: String = "", _ body: [String: Any?]? = nil) async -> Answer? {
        let (code, answer): (Int, Answer?) = await askStatus(path, body)
        return code == 200 ? answer : nil
    }

    private func forgetKeys(_ now: VoiceStackSnapshot) {
        if let keys = now.forgotten_keys, !keys.isEmpty { onForgottenKeys(keys) }
    }

    /// Allows a fresh generation sequence after the service connection drops and comes back.
    func resetGeneration() {
        minGeneration = nil
    }

    /// A slower answer with an older generation never replaces a newer state.
    private func accept(_ now: VoiceStackSnapshot) -> Bool {
        if let min = minGeneration, let incoming = now.generation, incoming < min { return false }
        if let incoming = now.generation { minGeneration = incoming }
        snapshot = now
        return true
    }

    func refresh() async {
        let before = revision
        if let now: VoiceStackSnapshot = await ask(), before == revision {
            forgetKeys(now)
            _ = accept(now)
        }
    }

    func refreshThinkers() async {
        while !Task.isCancelled {
            let before = revision
            guard let now: ThinksWith = await ask("thinks-with") else { return }
            // The list may still include a server just removed.
            guard before == revision else { continue }
            thinkers = now
            return
        }
    }

    func apply(_ now: VoiceStackSnapshot) {
        forgetKeys(now)
        if accept(now) { revision += 1 }
    }

    /// Takes back or keeps an unanswered change made by an AI or another app.
    /// Sends the mark the person saw; on 409 applies the returned state so the new sentence waits for a fresh press.
    @discardableResult
    func answerExternalChange(takeBack: Bool, mark: String? = nil) async -> String? {
        let before = lastChange
        var body: [String: Any?] = ["take_back": takeBack]
        if let mark { body["mark"] = mark }
        let task = Task { () -> String? in
            _ = await before?.value
            let (status, now): (Int, VoiceStackSnapshot?) = await askStatus("change", body)
            if let now {
                forgetKeys(now)
                revision += 1
                _ = accept(now)
                if status == 200 { return nil }
                if status == 409 {
                    if now.changed_by_other != nil, now.changed_by_other?.mark == mark {
                        return errorMessage ?? "Something else changed while you were looking."
                    }
                    return nil
                }
            }
            return errorMessage ?? "That didn't work. Try again."
        }
        lastChange = task
        return await task.value
    }

    /// Nil goes back to what the service does by itself. What went wrong comes back.
    @discardableResult
    func update(_ patch: [String: String?]) async -> String? {
        await change("", patch)
    }

    /// A slow earlier choice must never replace a later one.
    private func change(_ path: String, _ patch: [String: Any?]) async -> String? {
        let before = lastChange
        let change = Task { () -> String? in
            _ = await before?.value
            guard let now: VoiceStackSnapshot = await ask(path, patch) else { return errorMessage }
            forgetKeys(now)
            revision += 1
            _ = accept(now)
            return nil
        }
        lastChange = change
        return await change.value
    }

    /// Its id, or nil when the service doesn't take it.
    func addServer(_ kind: String, name: String, address: String, _ more: [String: Any] = [:]) async -> String? {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines), address = address.trimmingCharacters(in: .whitespacesAndNewlines)
        // A key goes by the id of its server, so no two servers ever have the same one, also when they share a name.
        let id = "own-" + name.lowercased().map { $0.isLetter || $0.isNumber ? String($0) : "-" }.joined() + "-" + UUID().uuidString.prefix(8).lowercased()
        return await register(["kind": kind, "id": id, "label": name, "base_url": address].merging(more) { $1 }) ? id : nil
    }

    /// A server that thinks. Nil, or why it isn't there. When its key can't be kept it goes again: without it, it would never answer.
    func addServer(name: String, address: String, key: String, keep: (String, String) -> Bool = { KeychainStore.save($0, account: $1) }) async -> String? {
        guard let id = await addServer("maker", name: name, address: address, ["has_key": !key.isEmpty]) else { return errorMessage }
        guard !key.isEmpty, !keep(key, BrainLaunch.keyAccount(ofServer: id)) else { return nil }
        let isGone = await removeServer("maker", id)
        return isGone ? "Your Mac didn't save the key. Try again." : "Your Mac didn't save the key of \(name). Remove it below, then add it again."
    }

    /// One that was turned off in an earlier version is asked again.
    func turnOn(_ server: ThinksWith.Own) async -> String? {
        let row: [String: Any] = ["kind": "maker", "id": server.id, "label": server.label, "base_url": server.base_url ?? "", "has_key": server.has_key == true]
        return await register(row) ? nil : errorMessage
    }

    func removeServer(_ kind: String, _ id: String) async -> Bool {
        await register(["kind": kind, "id": id, "remove": true])
    }

    private func register(_ row: [String: Any]) async -> Bool {
        guard await change("register", row) == nil else { return false }
        if row["kind"] as? String == "maker" { await refreshThinkers() }
        return true
    }

    nonisolated static func friendlyVoiceLabel(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "The usual one" }
        if trimmed == "default" { return "The usual one" }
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
