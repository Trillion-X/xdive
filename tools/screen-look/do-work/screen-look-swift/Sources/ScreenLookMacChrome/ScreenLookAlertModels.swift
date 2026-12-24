// ScreenLookMacChrome/ScreenLookAlertModels.swift
//
// Shared Open-DATA Codable models for configurable alert chimes and movable
// visual notification HUDs (zero closed enums for platforms, events, or sounds).
// Pure Foundation so macOS, iOS, and watchOS targets compile cleanly.

import Foundation

// MARK: - HUD Placement & Anchor

public struct AlertHudPlacement: Codable, Equatable, Sendable {
    public var mode: String           // "cornerPreset" | "freeDrag"
    public var anchorEdge: String     // "topRight" | "topLeft" | "bottomRight" | "bottomLeft"
    public var displayUUID: String
    public var preferredDisplayUUID: String
    public var normalizedX: Double    // 0.0 (left) ... 1.0 (right)
    public var normalizedY: Double    // 0.0 (top) ... 1.0 (bottom)

    public init(
        mode: String = "cornerPreset",
        anchorEdge: String = "topRight",
        displayUUID: String = "",
        preferredDisplayUUID: String = "",
        normalizedX: Double = 1.0,
        normalizedY: Double = 0.0
    ) {
        self.mode = mode
        self.anchorEdge = anchorEdge
        self.displayUUID = displayUUID
        self.preferredDisplayUUID = preferredDisplayUUID
        self.normalizedX = normalizedX
        self.normalizedY = normalizedY
    }

    enum CodingKeys: String, CodingKey {
        case mode
        case anchorEdge = "anchor_edge"
        case displayUUID = "display_uuid"
        case preferredDisplayUUID = "preferred_display_uuid"
        case normalizedX = "normalized_x"
        case normalizedY = "normalized_y"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        mode = (try? c.decode(String.self, forKey: .mode)) ?? "cornerPreset"
        anchorEdge = (try? c.decode(String.self, forKey: .anchorEdge)) ?? "topRight"
        displayUUID = (try? c.decode(String.self, forKey: .displayUUID)) ?? ""
        preferredDisplayUUID = (try? c.decode(String.self, forKey: .preferredDisplayUUID)) ?? displayUUID
        normalizedX = (try? c.decode(Double.self, forKey: .normalizedX)) ?? 1.0
        normalizedY = (try? c.decode(Double.self, forKey: .normalizedY)) ?? 0.0
    }

    public var growsDownward: Bool {
        if mode == "freeDrag" {
            return normalizedY < 0.55
        }
        return anchorEdge == "topRight" || anchorEdge == "topLeft"
    }

    public var isRightAligned: Bool {
        if mode == "freeDrag" {
            return normalizedX >= 0.5
        }
        return anchorEdge == "topRight" || anchorEdge == "bottomRight"
    }
}

// MARK: - Global Alert Preferences

public struct AlertPrefs: Codable, Equatable, Sendable {
    public var masterAudioEnabled: Bool
    public var masterVolume: Double
    public var activePackId: String
    public var outputDeviceUID: String
    public var disconnectPolicy: String       // "fail_closed_hud_only" | "fallback_default"
    public var antiSpamCooldownMs: Int
    public var hudEnabled: Bool
    public var hudHideFromOBS: Bool
    public var hudMaxVisible: Int
    public var hudInlineReply: Bool
    public var hudPlacement: AlertHudPlacement
    public var mutedAuthors: [String: String]
    public var mutedRules: [String: String]
    /// The rules side's quiet hours (`quiet_hours`); a row runs past midnight when its end is earlier than its start.
    public var quietHours: [QuietHoursRow]
    /// The zone the quiet hours are read in (`time_zone`); "" is this Mac's own zone.
    public var timeZone: String
    /// What a rule that says "general" follows (`general_when_to_fire`).
    public var generalWhenToFire: String

    public init(
        masterAudioEnabled: Bool = true,
        masterVolume: Double = 0.78,
        activePackId: String = "crisp-glass",
        outputDeviceUID: String = "",
        disconnectPolicy: String = "fail_closed_hud_only",
        antiSpamCooldownMs: Int = 2500,
        hudEnabled: Bool = true,
        hudHideFromOBS: Bool = true,
        hudMaxVisible: Int = 3,
        hudInlineReply: Bool = true,
        hudPlacement: AlertHudPlacement = AlertHudPlacement(),
        mutedAuthors: [String: String] = [:],
        mutedRules: [String: String] = [:],
        quietHours: [QuietHoursRow] = [],
        timeZone: String = "",
        generalWhenToFire: String = "when_chat_closed"
    ) {
        self.masterAudioEnabled = masterAudioEnabled
        self.masterVolume = masterVolume
        self.activePackId = activePackId
        self.outputDeviceUID = outputDeviceUID
        self.disconnectPolicy = disconnectPolicy
        self.antiSpamCooldownMs = antiSpamCooldownMs
        self.hudEnabled = hudEnabled
        self.hudHideFromOBS = hudHideFromOBS
        self.hudMaxVisible = hudMaxVisible
        self.hudInlineReply = hudInlineReply
        self.hudPlacement = hudPlacement
        self.mutedAuthors = mutedAuthors
        self.mutedRules = mutedRules
        self.quietHours = quietHours
        self.timeZone = timeZone
        self.generalWhenToFire = generalWhenToFire
    }

    enum CodingKeys: String, CodingKey {
        case masterAudioEnabled = "master_audio_enabled"
        case masterVolume = "master_volume"
        case activePackId = "active_pack_id"
        case outputDeviceUID = "output_device_uid"
        case disconnectPolicy = "disconnect_policy"
        case antiSpamCooldownMs = "anti_spam_cooldown_ms"
        case hudEnabled = "hud_enabled"
        case hudHideFromOBS = "hud_hide_from_obs"
        case hudMaxVisible = "hud_max_visible"
        case hudInlineReply = "hud_inline_reply"
        case hudPlacement = "hud_placement"
        case mutedAuthors = "muted_authors"
        case mutedRules = "muted_rules"
        case quietHours = "quiet_hours"
        case timeZone = "time_zone"
        case generalWhenToFire = "general_when_to_fire"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        masterAudioEnabled = (try? c.decode(Bool.self, forKey: .masterAudioEnabled)) ?? true
        masterVolume = (try? c.decode(Double.self, forKey: .masterVolume)) ?? 0.78
        activePackId = (try? c.decode(String.self, forKey: .activePackId)) ?? "crisp-glass"
        outputDeviceUID = (try? c.decode(String.self, forKey: .outputDeviceUID)) ?? ""
        disconnectPolicy = (try? c.decode(String.self, forKey: .disconnectPolicy)) ?? "fail_closed_hud_only"
        antiSpamCooldownMs = (try? c.decode(Int.self, forKey: .antiSpamCooldownMs)) ?? 2500
        hudEnabled = (try? c.decode(Bool.self, forKey: .hudEnabled)) ?? true
        hudHideFromOBS = (try? c.decode(Bool.self, forKey: .hudHideFromOBS)) ?? true
        hudMaxVisible = max(1, min(3, (try? c.decode(Int.self, forKey: .hudMaxVisible)) ?? 3))
        hudInlineReply = (try? c.decode(Bool.self, forKey: .hudInlineReply)) ?? true
        hudPlacement = (try? c.decode(AlertHudPlacement.self, forKey: .hudPlacement)) ?? AlertHudPlacement()
        mutedAuthors = (try? c.decode([String: String].self, forKey: .mutedAuthors)) ?? [:]
        mutedRules = (try? c.decode([String: String].self, forKey: .mutedRules)) ?? [:]
        quietHours = (try? c.decode([QuietHoursRow].self, forKey: .quietHours)) ?? []
        timeZone = (try? c.decode(String.self, forKey: .timeZone)) ?? ""
        generalWhenToFire = (try? c.decode(String.self, forKey: .generalWhenToFire)) ?? "when_chat_closed"
    }
}

// MARK: - Open-DATA Alert Rule

public struct AlertRuleMatchSpec: Codable, Equatable, Sendable {
    public var platforms: [String]
    public var eventKinds: [String]
    public var authorsAny: [String]
    public var rolesAny: [String]
    public var textContainsAny: [String]
    public var textRegex: String?
    public var firstTimeOnly: Bool
    public var questionsOnly: Bool
    public var mentionsHostOnly: Bool
    public var minAmountUsd: Double?
    public var minSilenceGapMs: Int?

    public init(
        platforms: [String] = ["*"],
        eventKinds: [String] = ["chat.message"],
        authorsAny: [String] = [],
        rolesAny: [String] = [],
        textContainsAny: [String] = [],
        textRegex: String? = nil,
        firstTimeOnly: Bool = false,
        questionsOnly: Bool = false,
        mentionsHostOnly: Bool = false,
        minAmountUsd: Double? = nil,
        minSilenceGapMs: Int? = nil
    ) {
        self.platforms = platforms
        self.eventKinds = eventKinds
        self.authorsAny = authorsAny
        self.rolesAny = rolesAny
        self.textContainsAny = textContainsAny
        self.textRegex = textRegex
        self.firstTimeOnly = firstTimeOnly
        self.questionsOnly = questionsOnly
        self.mentionsHostOnly = mentionsHostOnly
        self.minAmountUsd = minAmountUsd
        self.minSilenceGapMs = minSilenceGapMs
    }

    enum CodingKeys: String, CodingKey {
        case platforms
        case eventKinds = "event_kinds"
        case authorsAny = "authors_any"
        case rolesAny = "roles_any"
        case textContainsAny = "keywords_any"
        case legacyTextContainsAny = "text_contains_any"
        case textRegex = "regex"
        case legacyTextRegex = "text_regex"
        case firstTimeOnly = "first_time_only"
        case questionsOnly = "questions_only"
        case mentionsHostOnly = "mentions_host_only"
        case minAmountUsd = "min_amount_usd"
        case minSilenceGapMs = "min_silence_gap_ms"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        platforms = (try? c.decode([String].self, forKey: .platforms)) ?? ["*"]
        eventKinds = (try? c.decode([String].self, forKey: .eventKinds)) ?? ["chat.message"]
        authorsAny = (try? c.decode([String].self, forKey: .authorsAny)) ?? []
        rolesAny = (try? c.decode([String].self, forKey: .rolesAny)) ?? []
        textContainsAny = (try? c.decode([String].self, forKey: .textContainsAny))
            ?? (try? c.decode([String].self, forKey: .legacyTextContainsAny))
            ?? []
        let rx = (try? c.decodeIfPresent(String.self, forKey: .textRegex))
            ?? (try? c.decodeIfPresent(String.self, forKey: .legacyTextRegex))
        textRegex = (rx?.isEmpty == true) ? nil : rx
        firstTimeOnly = (try? c.decode(Bool.self, forKey: .firstTimeOnly)) ?? false
        questionsOnly = (try? c.decode(Bool.self, forKey: .questionsOnly)) ?? false
        mentionsHostOnly = (try? c.decode(Bool.self, forKey: .mentionsHostOnly)) ?? false
        minAmountUsd = try? c.decodeIfPresent(Double.self, forKey: .minAmountUsd)
        minSilenceGapMs = try? c.decodeIfPresent(Int.self, forKey: .minSilenceGapMs)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(platforms, forKey: .platforms)
        try c.encode(eventKinds, forKey: .eventKinds)
        try c.encode(authorsAny, forKey: .authorsAny)
        try c.encode(rolesAny, forKey: .rolesAny)
        try c.encode(textContainsAny, forKey: .textContainsAny)
        if let textRegex, !textRegex.isEmpty {
            try c.encode(textRegex, forKey: .textRegex)
        }
        try c.encode(firstTimeOnly, forKey: .firstTimeOnly)
        try c.encode(questionsOnly, forKey: .questionsOnly)
        try c.encode(mentionsHostOnly, forKey: .mentionsHostOnly)
        try c.encodeIfPresent(minAmountUsd, forKey: .minAmountUsd)
        try c.encodeIfPresent(minSilenceGapMs, forKey: .minSilenceGapMs)
    }
}

public struct AlertRuleSoundSpec: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var uri: String          // "pack:<pack>/<file>" | "chime:<preset>" | "file:///..." | "tts:say" | "silent" | "" (the event's own sound)
    public var volume: Double       // 0.0 ... 1.0
    public var cooldownMs: Int
    public var pan: Double          // -1.0 ... 1.0
    public var ttsEnabled: Bool

    public init(
        enabled: Bool = true,
        uri: String = "",
        volume: Double = 0.78,
        cooldownMs: Int = 2500,
        pan: Double = 0.0,
        ttsEnabled: Bool = false
    ) {
        self.enabled = enabled
        self.uri = uri
        self.volume = volume
        self.cooldownMs = cooldownMs
        self.pan = pan
        self.ttsEnabled = ttsEnabled
    }

    enum CodingKeys: String, CodingKey {
        case enabled, volume, pan
        case uri = "sound_uri"
        case legacyUri = "uri"
        case cooldownMs = "cooldown_ms"
        case ttsEnabled = "tts_enabled"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = (try? c.decode(Bool.self, forKey: .enabled)) ?? true
        uri = (try? c.decode(String.self, forKey: .uri))
            ?? (try? c.decode(String.self, forKey: .legacyUri))
            ?? ""
        volume = (try? c.decode(Double.self, forKey: .volume)) ?? 0.78
        cooldownMs = (try? c.decode(Int.self, forKey: .cooldownMs)) ?? 2500
        pan = (try? c.decode(Double.self, forKey: .pan)) ?? 0.0
        ttsEnabled = (try? c.decode(Bool.self, forKey: .ttsEnabled)) ?? false
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(enabled, forKey: .enabled)
        try c.encode(uri, forKey: .uri)
        try c.encode(volume, forKey: .volume)
        try c.encode(cooldownMs, forKey: .cooldownMs)
        try c.encode(pan, forKey: .pan)
        try c.encode(ttsEnabled, forKey: .ttsEnabled)
    }
}

public struct AlertRuleHudSpec: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var priority: String     // "normal" | "high" | "critical"
    public var accentTone: String   // "sky" | "landed" | "hold" | "cutaway"
    public var durationMs: Int?     // nil = adaptive read clock

    public init(
        enabled: Bool = true,
        priority: String = "normal",
        accentTone: String = "sky",
        durationMs: Int? = nil
    ) {
        self.enabled = enabled
        self.priority = priority
        self.accentTone = accentTone
        self.durationMs = durationMs
    }

    enum CodingKeys: String, CodingKey {
        case enabled, priority
        case accentTone = "accent_token"
        case legacyAccentTone = "accent_tone"
        case durationMs = "duration_ms"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = (try? c.decode(Bool.self, forKey: .enabled)) ?? true
        priority = (try? c.decode(String.self, forKey: .priority)) ?? "normal"
        accentTone = (try? c.decode(String.self, forKey: .accentTone))
            ?? (try? c.decode(String.self, forKey: .legacyAccentTone))
            ?? "sky"
        durationMs = try? c.decodeIfPresent(Int.self, forKey: .durationMs)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(enabled, forKey: .enabled)
        try c.encode(priority, forKey: .priority)
        try c.encode(accentTone, forKey: .accentTone)
        try c.encodeIfPresent(durationMs, forKey: .durationMs)
    }
}

public struct AlertRuleConfig: Codable, Identifiable, Equatable, Sendable {
    public var id: String
    public var label: String
    public var enabled: Bool
    public var priority: Int
    public var stopProcessing: Bool
    public var whenToFire: String       // "when_chat_closed" | "when_chat_open" | "always" | "when_unfocused" | "off"
    public var bypassStormCoalesce: Bool
    public var match: AlertRuleMatchSpec
    public var sound: AlertRuleSoundSpec
    public var hud: AlertRuleHudSpec

    public init(
        id: String = "rule-\(UUID().uuidString.prefix(8).lowercased())",
        label: String = "New Alert Rule",
        enabled: Bool = true,
        priority: Int = 120,
        stopProcessing: Bool = false,
        whenToFire: String = "when_chat_closed",
        bypassStormCoalesce: Bool = false,
        match: AlertRuleMatchSpec = AlertRuleMatchSpec(),
        sound: AlertRuleSoundSpec = AlertRuleSoundSpec(),
        hud: AlertRuleHudSpec = AlertRuleHudSpec()
    ) {
        self.id = id
        self.label = label
        self.enabled = enabled
        self.priority = priority
        self.stopProcessing = stopProcessing
        self.whenToFire = whenToFire
        self.bypassStormCoalesce = bypassStormCoalesce
        self.match = match
        self.sound = sound
        self.hud = hud
    }

    private struct ThrottlePayload: Codable {
        var cooldown_ms: Int?
        var bypass_storm_coalesce: Bool?
    }

    enum CodingKeys: String, CodingKey {
        case id, label, enabled, priority, match, hud
        case sound = "audio"
        case legacySound = "sound"
        case throttle
        case stopProcessing = "stop_processing"
        case whenToFire = "when_to_fire"
        case bypassStormCoalesce = "bypass_storm_coalesce"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(String.self, forKey: .id)) ?? "rule-\(UUID().uuidString.prefix(8).lowercased())"
        label = (try? c.decode(String.self, forKey: .label)) ?? "Alert Rule"
        enabled = (try? c.decode(Bool.self, forKey: .enabled)) ?? true
        priority = (try? c.decode(Int.self, forKey: .priority)) ?? 100
        stopProcessing = (try? c.decode(Bool.self, forKey: .stopProcessing)) ?? false
        whenToFire = (try? c.decode(String.self, forKey: .whenToFire)) ?? "when_chat_closed"
        let thr = try? c.decodeIfPresent(ThrottlePayload.self, forKey: .throttle)
        bypassStormCoalesce = (try? c.decode(Bool.self, forKey: .bypassStormCoalesce))
            ?? (thr?.bypass_storm_coalesce)
            ?? false
        match = (try? c.decode(AlertRuleMatchSpec.self, forKey: .match)) ?? AlertRuleMatchSpec()
        var decodedSound = (try? c.decode(AlertRuleSoundSpec.self, forKey: .sound))
            ?? (try? c.decode(AlertRuleSoundSpec.self, forKey: .legacySound))
            ?? AlertRuleSoundSpec()
        if let cd = thr?.cooldown_ms {
            decodedSound.cooldownMs = cd
        }
        sound = decodedSound
        hud = (try? c.decode(AlertRuleHudSpec.self, forKey: .hud)) ?? AlertRuleHudSpec()
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(label, forKey: .label)
        try c.encode(enabled, forKey: .enabled)
        try c.encode(priority, forKey: .priority)
        try c.encode(stopProcessing, forKey: .stopProcessing)
        try c.encode(whenToFire, forKey: .whenToFire)
        try c.encode(match, forKey: .match)
        try c.encode(sound, forKey: .sound)
        try c.encode(hud, forKey: .hud)
        try c.encode(
            ThrottlePayload(cooldown_ms: sound.cooldownMs, bypass_storm_coalesce: bypassStormCoalesce),
            forKey: .throttle
        )
    }
}

// MARK: - Sound Catalog & SSE Payloads

public struct AlertSoundCatalogItem: Codable, Identifiable, Equatable, Sendable {
    public var id: String { uri }
    public let uri: String
    public let label: String
    public let category: String     // "pack" | "chime" | "custom" | "silent"
    public let packId: String?
    public let filePath: String?
    public let description: String?

    public init(
        uri: String,
        label: String,
        category: String,
        packId: String? = nil,
        filePath: String? = nil,
        description: String? = nil
    ) {
        self.uri = uri
        self.label = label
        self.category = category
        self.packId = packId
        self.filePath = filePath
        self.description = description
    }

    enum CodingKeys: String, CodingKey {
        case uri, label, category, description
        case packId = "pack_id"
        case filePath = "file_path"
    }
}

public struct AlertConfigPayload: Codable, Equatable, Sendable {
    public let ok: Bool?
    public let prefs: AlertPrefs
    public let rules: [AlertRuleConfig]
    public let sounds: [AlertSoundCatalogItem]?
    public let watermarkSeq: Int?
    public let liveEpochId: String?

    public init(
        ok: Bool? = nil,
        prefs: AlertPrefs,
        rules: [AlertRuleConfig],
        sounds: [AlertSoundCatalogItem]? = nil,
        watermarkSeq: Int? = nil,
        liveEpochId: String? = nil
    ) {
        self.ok = ok
        self.prefs = prefs
        self.rules = rules
        self.sounds = sounds
        self.watermarkSeq = watermarkSeq
        self.liveEpochId = liveEpochId
    }

    enum CodingKeys: String, CodingKey {
        case ok, prefs, rules, sounds
        case watermarkSeq = "watermark_seq"
        case liveEpochId = "live_epoch_id"
    }
}

public struct AlertWatermarkPayload: Codable, Equatable, Sendable {
    public let liveEpochId: String
    public let watermarkSeq: Int
    public let serverMonoMs: Double?

    public init(
        liveEpochId: String,
        watermarkSeq: Int,
        serverMonoMs: Double? = nil
    ) {
        self.liveEpochId = liveEpochId
        self.watermarkSeq = watermarkSeq
        self.serverMonoMs = serverMonoMs
    }

    enum CodingKeys: String, CodingKey {
        case liveEpochId = "live_epoch_id"
        case watermarkSeq = "watermark_seq"
        case serverMonoMs = "server_mono_ms"
    }
}

public struct AlertDispatchPayload: Codable, Identifiable, Equatable, Sendable {
    public var id: String { alertId }
    public let alertId: String
    public let seq: Int
    public let liveEpochId: String?
    public let eventId: String?
    public let eventKind: String
    public let platform: String
    public let author: String
    public let text: String
    public let title: String?
    public let ruleId: String?
    public let ruleLabel: String?
    public let whenToFire: String
    public let playAudio: Bool
    public let soundUri: String?
    public let effectiveVolume: Double
    public let ruleVolume: Double
    public let soundPan: Double
    public let ttsText: String?
    public let showHud: Bool
    public let hudPriority: String
    public let accentTone: String
    public let dedupeKey: String
    public let burstCount: Int
    public let badges: [String]
    public let amountText: String?
    public let isTest: Bool
    public let serverMonoMs: Double?
    public let tsIso: String?

    private struct NestedResolvedRule: Decodable {
        let id: String?
        let label: String?
        let when_to_fire: String?
        let sound_uri: String?
        let volume: Double?
        let effective_volume: Double?
        let hud_priority: String?
        let accent_token: String?
    }
    private struct NestedAudio: Decodable {
        let play: Bool?
        let sound_uri: String?
        let volume: Double?
        let effective_volume: Double?
        let pan: Double?
        let tts_text: String?
    }
    private struct NestedHud: Decodable {
        let show: Bool?
        let priority: String?
        let accent_token: String?
        let title: String?
        let body: String?
        let badges: [String]?
        let dedupe_key: String?
        let platform: String?
        let author: String?
        let coalesced_count: Int?
    }
    private struct NestedEvent: Decodable {
        let event_id: String?
        let event_kind: String?
        let platform: String?
        let author: String?
        let text: String?
        let amount_usd: Double?
    }

    enum CodingKeys: String, CodingKey {
        case seq, platform, author, text, title, badges
        case alertId = "alert_id"
        case alertSeq = "alert_seq"
        case serverSeq = "server_seq"
        case liveEpochId = "live_epoch_id"
        case eventId = "event_id"
        case eventKind = "event_kind"
        case ruleId = "rule_id"
        case ruleLabel = "rule_label"
        case whenToFire = "when_to_fire"
        case playAudio = "play_audio"
        case soundUri = "sound_uri"
        case effectiveVolume = "effective_volume"
        case ruleVolume = "rule_volume"
        case soundPan = "sound_pan"
        case ttsText = "tts_text"
        case showHud = "show_hud"
        case hudPriority = "hud_priority"
        case accentTone = "accent_tone"
        case dedupeKey = "dedupe_key"
        case burstCount = "burst_count"
        case coalescedCount = "coalesced_count"
        case amountText = "amount_text"
        case isTest = "is_test"
        case serverMonoMs = "server_mono_ms"
        case tsIso = "ts_iso"
        case resolvedRule = "resolved_rule"
        case nestedAudio = "audio"
        case nestedHud = "hud"
        case nestedEvent = "event"
    }

    public init(
        alertId: String,
        seq: Int = 0,
        liveEpochId: String? = nil,
        eventId: String? = nil,
        eventKind: String = "chat.message",
        platform: String = "",
        author: String = "@viewer",
        text: String = "",
        title: String? = nil,
        ruleId: String? = nil,
        ruleLabel: String? = nil,
        whenToFire: String = "when_chat_closed",
        playAudio: Bool = true,
        soundUri: String? = nil,
        effectiveVolume: Double = 0.78,
        ruleVolume: Double = 0.78,
        soundPan: Double = 0.0,
        ttsText: String? = nil,
        showHud: Bool = true,
        hudPriority: String = "normal",
        accentTone: String = "sky",
        dedupeKey: String = "",
        burstCount: Int = 1,
        badges: [String] = [],
        amountText: String? = nil,
        isTest: Bool = false,
        serverMonoMs: Double? = nil,
        tsIso: String? = nil
    ) {
        self.alertId = alertId
        self.seq = seq
        self.liveEpochId = liveEpochId
        self.eventId = eventId
        self.eventKind = eventKind
        self.platform = platform
        self.author = author
        self.text = text
        self.title = title
        self.ruleId = ruleId
        self.ruleLabel = ruleLabel
        self.whenToFire = whenToFire
        self.playAudio = playAudio
        self.soundUri = soundUri
        self.effectiveVolume = effectiveVolume
        self.ruleVolume = ruleVolume
        self.soundPan = soundPan
        self.ttsText = ttsText
        self.showHud = showHud
        self.hudPriority = hudPriority
        self.accentTone = accentTone
        self.dedupeKey = dedupeKey.isEmpty ? "\(platform)|\(author.lowercased())|\(eventKind)" : dedupeKey
        self.burstCount = max(1, burstCount)
        self.badges = badges
        self.amountText = amountText
        self.isTest = isTest
        self.serverMonoMs = serverMonoMs
        self.tsIso = tsIso
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let rr = try? c.decodeIfPresent(NestedResolvedRule.self, forKey: .resolvedRule)
        let na = try? c.decodeIfPresent(NestedAudio.self, forKey: .nestedAudio)
        let nh = try? c.decodeIfPresent(NestedHud.self, forKey: .nestedHud)
        let ne = try? c.decodeIfPresent(NestedEvent.self, forKey: .nestedEvent)

        alertId = (try? c.decode(String.self, forKey: .alertId)) ?? UUID().uuidString
        seq = (try? c.decode(Int.self, forKey: .alertSeq))
            ?? (try? c.decode(Int.self, forKey: .serverSeq))
            ?? (try? c.decode(Int.self, forKey: .seq))
            ?? 0
        liveEpochId = try? c.decodeIfPresent(String.self, forKey: .liveEpochId)
        eventId = (try? c.decodeIfPresent(String.self, forKey: .eventId)) ?? ne?.event_id
        eventKind = (try? c.decode(String.self, forKey: .eventKind)) ?? ne?.event_kind ?? "chat.message"
        platform = (try? c.decode(String.self, forKey: .platform)) ?? nh?.platform ?? ne?.platform ?? ""
        author = (try? c.decode(String.self, forKey: .author)) ?? nh?.author ?? ne?.author ?? "@viewer"
        text = (try? c.decode(String.self, forKey: .text)) ?? nh?.body ?? ne?.text ?? ""
        title = (try? c.decodeIfPresent(String.self, forKey: .title)) ?? nh?.title
        ruleId = (try? c.decodeIfPresent(String.self, forKey: .ruleId)) ?? rr?.id
        ruleLabel = (try? c.decodeIfPresent(String.self, forKey: .ruleLabel)) ?? rr?.label
        whenToFire = (try? c.decode(String.self, forKey: .whenToFire)) ?? rr?.when_to_fire ?? "when_chat_closed"
        playAudio = (try? c.decode(Bool.self, forKey: .playAudio)) ?? na?.play ?? true
        soundUri = (try? c.decodeIfPresent(String.self, forKey: .soundUri)) ?? na?.sound_uri ?? rr?.sound_uri
        effectiveVolume = (try? c.decode(Double.self, forKey: .effectiveVolume)) ?? na?.effective_volume ?? rr?.effective_volume ?? 0.78
        ruleVolume = (try? c.decode(Double.self, forKey: .ruleVolume)) ?? na?.volume ?? rr?.volume ?? effectiveVolume
        soundPan = (try? c.decode(Double.self, forKey: .soundPan)) ?? na?.pan ?? 0.0
        ttsText = (try? c.decodeIfPresent(String.self, forKey: .ttsText)) ?? na?.tts_text
        showHud = (try? c.decode(Bool.self, forKey: .showHud)) ?? nh?.show ?? true
        hudPriority = (try? c.decode(String.self, forKey: .hudPriority)) ?? nh?.priority ?? rr?.hud_priority ?? "normal"
        accentTone = (try? c.decode(String.self, forKey: .accentTone)) ?? nh?.accent_token ?? rr?.accent_token ?? "sky"
        dedupeKey = (try? c.decode(String.self, forKey: .dedupeKey)) ?? nh?.dedupe_key ?? "\(platform)|\(author.lowercased())|\(eventKind)"
        burstCount = max(
            1,
            (try? c.decode(Int.self, forKey: .burstCount))
                ?? (try? c.decode(Int.self, forKey: .coalescedCount))
                ?? nh?.coalesced_count
                ?? 1
        )
        badges = (try? c.decode([String].self, forKey: .badges)) ?? nh?.badges ?? []
        if let explicitAmt = try? c.decodeIfPresent(String.self, forKey: .amountText) {
            amountText = explicitAmt
        } else if let usd = ne?.amount_usd, usd > 0 {
            amountText = String(format: "$%.2f", usd)
        } else {
            amountText = nil
        }
        isTest = (try? c.decode(Bool.self, forKey: .isTest)) ?? false
        serverMonoMs = try? c.decodeIfPresent(Double.self, forKey: .serverMonoMs)
        tsIso = try? c.decodeIfPresent(String.self, forKey: .tsIso)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(alertId, forKey: .alertId)
        try c.encode(seq, forKey: .seq)
        try c.encodeIfPresent(liveEpochId, forKey: .liveEpochId)
        try c.encodeIfPresent(eventId, forKey: .eventId)
        try c.encode(eventKind, forKey: .eventKind)
        try c.encode(platform, forKey: .platform)
        try c.encode(author, forKey: .author)
        try c.encode(text, forKey: .text)
        try c.encodeIfPresent(title, forKey: .title)
        try c.encodeIfPresent(ruleId, forKey: .ruleId)
        try c.encodeIfPresent(ruleLabel, forKey: .ruleLabel)
        try c.encode(whenToFire, forKey: .whenToFire)
        try c.encode(playAudio, forKey: .playAudio)
        try c.encodeIfPresent(soundUri, forKey: .soundUri)
        try c.encode(effectiveVolume, forKey: .effectiveVolume)
        try c.encode(ruleVolume, forKey: .ruleVolume)
        try c.encode(soundPan, forKey: .soundPan)
        try c.encodeIfPresent(ttsText, forKey: .ttsText)
        try c.encode(showHud, forKey: .showHud)
        try c.encode(hudPriority, forKey: .hudPriority)
        try c.encode(accentTone, forKey: .accentTone)
        try c.encode(dedupeKey, forKey: .dedupeKey)
        try c.encode(burstCount, forKey: .burstCount)
        try c.encode(badges, forKey: .badges)
        try c.encodeIfPresent(amountText, forKey: .amountText)
        try c.encode(isTest, forKey: .isTest)
        try c.encodeIfPresent(serverMonoMs, forKey: .serverMonoMs)
        try c.encodeIfPresent(tsIso, forKey: .tsIso)
    }
}
