// ScreenLookMacChrome/SoundCatalog.swift
//
// The shared sound catalog (tools/capture-and-play-live-audio/read-data/sound-design-catalog.json) read into plain
// values: chime presets per set, synth profiles, pack pitch and labels, event labels, rules and the file kinds.
// Pure Foundation. It reads the JSON it is given and names no app, no person and no platform.

import Foundation

/// What is wrong with the catalog, named so the fix is obvious.
public enum SoundCatalogError: Error, Equatable, CustomStringConvertible {
    case unreadable(path: String)
    case missing(key: String)

    public var description: String {
        switch self {
        case .unreadable(let path):
            return "The sound catalog could not be read at \(path). Put sound-design-catalog.json back in tools/capture-and-play-live-audio/read-data/."
        case .missing(let key):
            return "The sound catalog has no valid \(key). Fix it in sound-design-catalog.json."
        }
    }
}

/// One made-up note: a tone that starts, rings and fades. Same keys as the catalog's `procedural_notes`.
public struct SoundNote: Equatable, Sendable, Decodable {
    public var freqHz: Double
    public var freqEndHz: Double?
    public var startMs: Double
    public var durationMs: Double
    public var gain: Double
    public var attackMs: Double?
    public var decayMs: Double?
    public var harmonics: [SoundHarmonic]

    public init(
        freqHz: Double,
        freqEndHz: Double? = nil,
        startMs: Double,
        durationMs: Double,
        gain: Double,
        attackMs: Double? = nil,
        decayMs: Double? = nil,
        harmonics: [SoundHarmonic] = []
    ) {
        self.freqHz = freqHz
        self.freqEndHz = freqEndHz
        self.startMs = startMs
        self.durationMs = durationMs
        self.gain = gain
        self.attackMs = attackMs
        self.decayMs = decayMs
        self.harmonics = harmonics
    }

    enum CodingKeys: String, CodingKey {
        case freqHz = "freq_hz"
        case freqEndHz = "freq_end_hz"
        case startMs = "start_ms"
        case durationMs = "duration_ms"
        case gain
        case attackMs = "attack_ms"
        case decayMs = "decay_ms"
        case harmonics
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        freqHz = try c.decode(Double.self, forKey: .freqHz)
        freqEndHz = try c.decodeIfPresent(Double.self, forKey: .freqEndHz)
        startMs = try c.decode(Double.self, forKey: .startMs)
        durationMs = try c.decode(Double.self, forKey: .durationMs)
        gain = try c.decode(Double.self, forKey: .gain)
        attackMs = try c.decodeIfPresent(Double.self, forKey: .attackMs)
        decayMs = try c.decodeIfPresent(Double.self, forKey: .decayMs)
        harmonics = try c.decodeIfPresent([SoundHarmonic].self, forKey: .harmonics) ?? []
    }
}

/// A partial tone at `ratio` times the note's frequency, at `gain` of it.
public struct SoundHarmonic: Equatable, Sendable, Decodable {
    public var ratio: Double
    public var gain: Double

    public init(ratio: Double, gain: Double) {
        self.ratio = ratio
        self.gain = gain
    }
}

/// How made-up notes become samples. The numbers come from `synth_profiles` in the catalog.
/// `stream` and `voice` are the two shapes the two apps had; each keeps its own exact formula.
public struct SoundSynthProfile: Equatable, Sendable {
    public enum Shape: String, Sendable {
        case stream
        case voice
    }

    public var shape: Shape
    public var sampleRate: Int
    public var level: Double
    // stream shape
    public var tailFadeFrames: Int
    public var peakCeiling: Double?
    public var padMs: Double
    public var minFrames: Int
    public var minAttackSeconds: Double
    public var minDecaySeconds: Double
    public var minDurationSeconds: Double
    // voice shape
    public var clamp: Double
    public var padSamples: Int
    public var defaultAttackMs: Double
    public var defaultDecayFraction: Double

    public init(name: String, row: [String: Any]) throws {
        func number(_ key: String) throws -> Double {
            guard let value = row[key] as? Double else {
                throw SoundCatalogError.missing(key: "synth_profiles.\(name).\(key)")
            }
            return value
        }
        guard let shape = Shape(rawValue: (row["shape"] as? String) ?? "") else {
            throw SoundCatalogError.missing(key: "synth_profiles.\(name).shape (stream or voice)")
        }
        self.shape = shape
        sampleRate = Int(try number("sample_rate_hz"))
        level = try number("level")
        switch shape {
        case .stream:
            tailFadeFrames = Int(try number("tail_fade_frames"))
            peakCeiling = row["peak_ceiling"] as? Double
            padMs = try number("pad_ms")
            minFrames = Int(try number("min_frames"))
            minAttackSeconds = try number("min_attack_s")
            minDecaySeconds = try number("min_decay_s")
            minDurationSeconds = try number("min_duration_s")
            clamp = 0
            padSamples = 0
            defaultAttackMs = 0
            defaultDecayFraction = 0
        case .voice:
            tailFadeFrames = 0
            peakCeiling = nil
            padMs = 0
            minFrames = 0
            minAttackSeconds = 0
            minDecaySeconds = 0
            minDurationSeconds = 0
            clamp = try number("clamp")
            padSamples = Int(try number("pad_samples"))
            defaultAttackMs = try number("default_attack_ms")
            defaultDecayFraction = try number("default_decay_fraction")
        }
    }
}

/// One chime preset: a named made-up sound, such as the `chime:soft-marimba` uri.
public struct SoundPreset: Equatable, Sendable {
    public var uri: String
    public var label: String
    public var description: String
    public var listed: Bool
    public var aliases: [String]
    public var notes: [SoundNote]
}

/// The presets one app plays, with the synth profile for presets and for made-up notes of events.
public struct SoundPresetSet: Equatable, Sendable {
    public var id: String
    public var presets: [SoundPreset]
    public var profile: SoundSynthProfile
    public var eventProfile: SoundSynthProfile
}

/// One sound pack: a folder of event files, with its pitch for made-up notes.
public struct SoundPackInfo: Equatable, Sendable {
    public var id: String
    public var label: String
    public var description: String
    public var silent: Bool
    public var pitchShift: Double
}

/// One event that can make a sound, with the made-up notes it falls back to.
public struct SoundCatalogEvent: Equatable, Sendable {
    public var id: String
    public var label: String
    public var notes: [SoundNote]
    public var fallbackPreset: String
}

public struct SoundCatalog: Equatable, Sendable {
    /// File extensions a sound file may have, in the order they are looked for (`wav` first).
    public var fileKinds: [String] = []
    public var defaultPack: String = ""
    public var defaultSound: String = ""
    public var defaultRule: String = ""
    public var packs: [SoundPackInfo] = []
    public var events: [SoundCatalogEvent] = []
    public var rules: [SoundRule] = []
    public var aliases: [String: String] = [:]
    public var sets: [SoundPresetSet] = []

    public init() {}

    public static let empty = SoundCatalog()

    public static func load(from url: URL) throws -> SoundCatalog {
        guard let data = try? Data(contentsOf: url) else {
            throw SoundCatalogError.unreadable(path: url.path)
        }
        return try SoundCatalog(json: data)
    }

    public init(json data: Data) throws {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw SoundCatalogError.unreadable(path: "(the file is not a JSON object)")
        }
        let drop = try Self.object(root, "user_drop_in_contract")
        fileKinds = try Self.array(drop, "supported_extensions", in: "user_drop_in_contract").compactMap { raw in
            (raw as? String)?.trimmingCharacters(in: CharacterSet(charactersIn: ". ")).lowercased()
        }.filter { !$0.isEmpty }
        defaultPack = try Self.string(drop, "default_pack", in: "user_drop_in_contract")
        defaultRule = try Self.string(drop, "default_play_rule", in: "user_drop_in_contract")
        defaultSound = try Self.string(root, "default_sound", in: "top level")

        let packRows = try Self.object(root, "sound_cue_packs")
        let order = (root["sound_pack_order"] as? [String]) ?? []
        let rest = packRows.keys.sorted().filter { !order.contains($0) }
        packs = (order + rest).compactMap { id in
            guard let row = packRows[id] as? [String: Any] else { return nil }
            return SoundPackInfo(
                id: id,
                label: (row["label"] as? String) ?? id,
                description: (row["description"] as? String) ?? "",
                silent: (row["silent"] as? Bool) ?? false,
                pitchShift: (row["pitch_shift"] as? Double) ?? 1.0
            )
        }

        events = try Self.array(root, "sound_cue_events", in: "top level").compactMap { raw in
            guard let row = raw as? [String: Any], let id = row["id"] as? String, !id.isEmpty else { return nil }
            return SoundCatalogEvent(
                id: id,
                label: (row["label"] as? String) ?? id,
                notes: try Self.notes(row["procedural_notes"], for: id),
                fallbackPreset: (row["fallback_preset"] as? String) ?? ""
            )
        }

        rules = try Self.array(root, "context_play_rules", in: "top level").compactMap { raw in
            guard let row = raw as? [String: Any], let id = row["id"] as? String, !id.isEmpty else { return nil }
            return SoundRule(
                id: id,
                label: (row["label"] as? String) ?? id,
                description: (row["description"] as? String) ?? "",
                predicate: (row["plain_predicate"] as? String) ?? "false"
            )
        }

        aliases = (root["legacy_preset_aliases"] as? [String: String]) ?? [:]

        let profileRows = try Self.object(root, "synth_profiles")
        var profiles: [String: SoundSynthProfile] = [:]
        for (name, raw) in profileRows {
            guard let row = raw as? [String: Any] else {
                throw SoundCatalogError.missing(key: "synth_profiles.\(name)")
            }
            profiles[name] = try SoundSynthProfile(name: name, row: row)
        }

        let setRows = try Self.object(root, "chime_sets")
        sets = try setRows.keys.sorted().map { id in
            guard let row = setRows[id] as? [String: Any],
                  let presetsKey = row["presets"] as? String,
                  let profileName = row["profile"] as? String,
                  let eventProfileName = row["event_profile"] as? String else {
                throw SoundCatalogError.missing(key: "chime_sets.\(id) (presets, profile, event_profile)")
            }
            guard let profile = profiles[profileName] else {
                throw SoundCatalogError.missing(key: "synth_profiles.\(profileName)")
            }
            guard let eventProfile = profiles[eventProfileName] else {
                throw SoundCatalogError.missing(key: "synth_profiles.\(eventProfileName)")
            }
            return SoundPresetSet(
                id: id,
                presets: try Self.presets(root[presetsKey], key: presetsKey),
                profile: profile,
                eventProfile: eventProfile
            )
        }
    }

    // MARK: Lookups

    public func set(_ id: String) -> SoundPresetSet? {
        sets.first { $0.id == id }
    }

    public func pack(_ id: String) -> SoundPackInfo? {
        packs.first { $0.id == id }
    }

    public func event(_ id: String) -> SoundCatalogEvent? {
        events.first { $0.id == id }
    }

    public func rule(_ id: String) -> SoundRule? {
        rules.first { $0.id == id }
    }

    /// The uri of the preset a chime uri names in this set: an alias, a legacy name, or the uri itself. Nil if none.
    public func presetURI(for raw: String, in set: SoundPresetSet) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let wanted = aliases[trimmed] ?? trimmed
        if let direct = set.presets.first(where: { $0.uri == wanted }) { return direct.uri }
        return set.presets.first(where: { $0.aliases.contains(wanted) })?.uri
    }

    /// The made-up notes for an event in a set, pitched by the pack. An event with its own notes uses them; any other
    /// uses its fallback preset, or the catalog's default sound. Nil when the set has no such preset.
    public func madeUpNotes(eventId: String, in set: SoundPresetSet, packId: String, pitched: Bool = true) -> (notes: [SoundNote], presetLabel: String?)? {
        let descriptor = event(eventId)
        var notes = descriptor?.notes ?? []
        var presetLabel: String? = nil
        if notes.isEmpty {
            let wanted = descriptor.map { $0.fallbackPreset.isEmpty ? defaultSound : $0.fallbackPreset } ?? defaultSound
            guard let uri = presetURI(for: wanted, in: set) ?? presetURI(for: defaultSound, in: set),
                  let preset = set.presets.first(where: { $0.uri == uri }) else {
                return nil
            }
            notes = preset.notes
            presetLabel = preset.label
        }
        let shift = pitched ? (pack(packId)?.pitchShift ?? 1.0) : 1.0
        return (SoundMaker.pitched(notes, by: shift), presetLabel)
    }

    // MARK: Parsing helpers

    private static func object(_ root: [String: Any], _ key: String) throws -> [String: Any] {
        guard let value = root[key] as? [String: Any] else { throw SoundCatalogError.missing(key: key) }
        return value
    }

    private static func array(_ root: [String: Any], _ key: String, in place: String) throws -> [Any] {
        guard let value = root[key] as? [Any] else { throw SoundCatalogError.missing(key: "\(key) in \(place)") }
        return value
    }

    private static func string(_ root: [String: Any], _ key: String, in place: String) throws -> String {
        guard let value = root[key] as? String else { throw SoundCatalogError.missing(key: "\(key) in \(place)") }
        return value
    }

    private static func notes(_ raw: Any?, for id: String) throws -> [SoundNote] {
        guard let raw else { return [] }
        guard let data = try? JSONSerialization.data(withJSONObject: raw),
              let decoded = try? JSONDecoder().decode([SoundNote].self, from: data) else {
            throw SoundCatalogError.missing(key: "valid procedural_notes for \(id)")
        }
        return decoded
    }

    /// Voice presets are a map keyed by uri, listed by label. Stream presets are a list, kept in order.
    private static func presets(_ raw: Any?, key: String) throws -> [SoundPreset] {
        if let map = raw as? [String: [String: Any]] {
            return try map.compactMap { uri, row -> SoundPreset? in
                if (row["kind"] as? String) == "silent" { return nil }
                return SoundPreset(
                    uri: uri,
                    label: (row["label"] as? String) ?? uri,
                    description: (row["description"] as? String) ?? "",
                    listed: true,
                    aliases: [],
                    notes: try notes(row["notes"], for: uri)
                )
            }.sorted { $0.label.localizedCaseInsensitiveCompare($1.label) == .orderedAscending }
        }
        if let list = raw as? [[String: Any]] {
            return try list.compactMap { row -> SoundPreset? in
                guard let uri = row["uri"] as? String, !uri.isEmpty else { return nil }
                return SoundPreset(
                    uri: uri,
                    label: (row["label"] as? String) ?? uri,
                    description: (row["description"] as? String) ?? "",
                    listed: (row["listed"] as? Bool) ?? true,
                    aliases: (row["aliases"] as? [String]) ?? [],
                    notes: try notes(row["notes"], for: uri)
                )
            }
        }
        throw SoundCatalogError.missing(key: "\(key) (a map of presets or a list of presets)")
    }
}
