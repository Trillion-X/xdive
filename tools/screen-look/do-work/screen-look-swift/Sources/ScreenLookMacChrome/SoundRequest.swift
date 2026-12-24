// ScreenLookMacChrome/SoundRequest.swift
//
// What the app asks for (a SoundRequest), what the player answers (a SoundOutcome), why a sound is held back
// (a SoundHold), and the gate that decides the hold before any output or file is touched. Pure.

import Foundation

/// One sound to play for one event. Every field the app knows is passed here; nothing is read from a person's files.
public struct SoundRequest: Sendable {
    /// The rule value that follows the general rule: the rules side's `when_to_fire: "general"`.
    public static let general = "general"

    public var eventId: String
    /// The rule's sound: a file path, `pack:<pack>/<file>`, `chime:<preset>`, `silent`, `tts:say`, or "" for the event's own sound.
    public var uri: String
    /// This rule's volume, 0...1.
    public var volume: Double
    /// The app's master volume, 0...1.
    public var masterVolume: Double
    /// Stereo position, -1...1.
    public var pan: Double
    /// Words to speak through the same output, or nil.
    public var ttsText: String?
    /// Plays on the priority voice and ducks the others while it plays.
    public var isPriority: Bool
    /// The app's master switch for sound.
    public var masterEnabled: Bool
    /// The pack to take sounds from, or nil for the catalog's default pack.
    public var packId: String?
    /// A rule id, or `general` to follow the general rule.
    public var rule: String
    /// What the app says is open on screen, as plain strings: "chat expanded", "menu open", "do not disturb", and so on.
    public var openStates: Set<String>
    /// Quiet-hours rows the app decided on. Empty when the rules side already decided.
    public var quietHours: [QuietHoursRow]
    /// The rule's `bypass_panic_mute`: while quiet hours are active, every rule is held except one with this set.
    public var bypassPanicMute: Bool
    /// Sound is held until this moment, or nil. Previews are not held.
    public var snoozedUntil: Date?
    /// Plays only while the output is headphones (Bluetooth or wired). Previews are not held.
    public var headphonesOnly: Bool
    public var now: Date
    public var calendar: Calendar

    public init(
        eventId: String,
        uri: String = "",
        volume: Double,
        masterVolume: Double,
        pan: Double = 0,
        ttsText: String? = nil,
        isPriority: Bool = false,
        masterEnabled: Bool = true,
        packId: String? = nil,
        rule: String = SoundRequest.general,
        openStates: Set<String> = [],
        quietHours: [QuietHoursRow] = [],
        bypassPanicMute: Bool = false,
        snoozedUntil: Date? = nil,
        headphonesOnly: Bool = false,
        now: Date = Date(),
        calendar: Calendar = .current
    ) {
        self.bypassPanicMute = bypassPanicMute
        self.snoozedUntil = snoozedUntil
        self.headphonesOnly = headphonesOnly
        self.eventId = eventId
        self.uri = uri
        self.volume = volume
        self.masterVolume = masterVolume
        self.pan = pan
        self.ttsText = ttsText
        self.isPriority = isPriority
        self.masterEnabled = masterEnabled
        self.packId = packId
        self.rule = rule
        self.openStates = openStates
        self.quietHours = quietHours
        self.now = now
        self.calendar = calendar
    }
}

/// What happened to a request: it played (and the label of what played), or it was held back and why.
public enum SoundOutcome: Equatable, Sendable {
    case played(label: String)
    case heldBack(SoundHold)

    public var played: Bool {
        if case .played = self { return true }
        return false
    }
}

/// What `SoundPlayer.answer` says a request would do: the sound it would use (its label and file, nil for a made-up
/// or preset sound) and its gain, or why it is held back.
public enum SoundAnswer: Equatable, Sendable {
    case held(SoundHold)
    case wouldPlay(label: String, file: String?, gain: Float)

    public var played: Bool {
        if case .wouldPlay = self { return true }
        return false
    }
}

/// Why a sound did not play. Each reason names what to look at.
public enum SoundHold: Equatable, Sendable {
    /// Sound is off, the master or the rule is at zero, or the pack is silent.
    case muted
    /// The rule's sound is "silent" and there is no speech.
    case silentSound
    /// An active quiet-hours row covers now.
    case quietHours(label: String)
    /// The event's rule does not allow sound with the screen as it is.
    case ruleClosed(label: String)
    /// The chosen output is gone and the policy holds sound rather than moving it.
    case noSpeaker(warning: String)
    /// Nothing could be found or made, or the engine would not start.
    case noSound(reason: String)
    /// The person snoozed sound until this moment.
    case snoozed(until: Date)
    /// The request wants headphones and the output is not headphones.
    case notHeadphones
    /// Plain words to show a person.
    public var words: String {
        switch self {
        case .muted: return "Sound is muted."
        case .silentSound: return "This rule is silent."
        case .quietHours(let label): return "Held back by quiet hours: \(label)."
        case .ruleClosed(let label): return "Held back by the rule: \(label)."
        case .noSpeaker(let warning): return warning
        case .noSound(let reason): return reason
        case .snoozed(let until):
            let time = DateFormatter.localizedString(from: until, dateStyle: .none, timeStyle: .short)
            return "Snoozed until \(time)."
        case .notHeadphones: return "Only plays while headphones are on."
        }
    }
}

public enum SoundGate {
    /// The reason a request is held back before any output or file is looked at. Nil when it may play.
    /// Order: muted, silent rule, quiet hours, then the rule's condition.
    public static func hold(_ request: SoundRequest, pack: String, rule: SoundRule, panicMuted: Bool = false) -> SoundHold? {
        let packName = pack.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !panicMuted,
              request.masterEnabled,
              request.masterVolume > 0.001,
              request.volume > 0.001,
              packName != "silent"
        else {
            return .muted
        }

        let uri = request.uri.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let speech = (request.ttsText ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if uri == "silent" && speech.isEmpty {
            return .silentSound
        }

        if let until = request.snoozedUntil, until > request.now {
            return .snoozed(until: until)
        }

        // Quiet hours hold every rule except one with bypass_panic_mute (the rules side's rule)
        if !request.bypassPanicMute,
           let window = QuietHours.activeRow(in: request.quietHours, at: request.now, calendar: request.calendar) {
            return .quietHours(label: window.label)
        }

        if !SoundOpenStates.holds(rule.predicate, open: request.openStates) {
            return .ruleClosed(label: rule.label)
        }
        return nil
    }
}

public enum SoundLevels {
    /// The gain a sound plays at: master times rule, curved. The first app's curve, kept exactly.
    public static func gain(master: Double, rule: Double, curve: Double = 1.8) -> Float {
        let clampedMaster = max(0.0, min(1.0, master))
        let clampedRule = max(0.0, min(1.0, rule))
        return Float(pow(clampedMaster * clampedRule, curve))
    }

    /// A preview is never quieter than its floor, so a preview can always be heard.
    public static func previewVolume(_ volume: Double, floor: Double) -> Double {
        max(floor, volume)
    }
}
