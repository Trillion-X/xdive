// ScreenLookMacChrome/SoundPlayerSettings.swift
//
// Everything an app gives the sound player: its folders, its labels, which preset set it plays, its fallback file
// name, its general rule, its preview floors and how many sounds it keeps. The player has no defaults that name an
// app, a person, a folder or a platform. Pure value.

import Foundation

public struct SoundPlayerSettings: Sendable {
    /// The folders the app keeps sounds in.
    public var places: SoundPlaces
    /// The catalog key of the chime presets this app plays: "voice" or "stream" in the shared catalog.
    public var chimeSet: String
    /// The file name (without extension) a pack uses when an event has no file of its own, such as "coordinator.reply".
    /// Empty means no fallback file.
    public var fallbackFileName: String
    /// Labels the app shows for event names. Events it does not name use the catalog's label.
    public var labels: [String: String]
    /// The shared catalog file. Nil means the catalog beside this package.
    public var catalogURL: URL?
    /// The general rule (the rules side's pref `general_when_to_fire`), used by a rule that says `general`.
    /// Nil means the catalog's default rule.
    public var generalWhenToFire: String?
    /// The quietest a preview of one event plays (its volume is raised to this floor).
    public var previewFloorEvent: Double
    /// The quietest a preview of one rule plays.
    public var previewFloorRule: Double
    /// Sounds kept at once. The player keeps at most six: its free voices plus one priority voice.
    public var soundsKept: Int
    /// The exponent a sound's gain follows: (master x rule) to this power. 1.8 is the first app's curve; 1.0 is linear.
    public var loudnessCurve: Double
    /// The level of the output before its peak limiter, 0...1. 1.0 adds no trim. The first app keeps 0.8912509 (-1 dB).
    public var outputLevel: Double
    /// Whether a made-up sound (no file) follows the pack's pitch. true is the shared default; a first app that
    /// played made-up sounds unpitched sets false.
    public var pitchMadeUpSounds: Bool

    /// The most sounds the player keeps at once.
    public static let mostSoundsKept = 6

    /// `soundsKept` clamped to 1...6.
    public var keptSounds: Int {
        min(Self.mostSoundsKept, max(1, soundsKept))
    }

    public init(
        places: SoundPlaces,
        chimeSet: String,
        fallbackFileName: String,
        labels: [String: String] = [:],
        catalogURL: URL? = nil,
        generalWhenToFire: String? = nil,
        previewFloorEvent: Double = 0.18,
        previewFloorRule: Double = 0.25,
        soundsKept: Int = SoundPlayerSettings.mostSoundsKept,
        loudnessCurve: Double = 1.8,
        outputLevel: Double = 0.8912509,
        pitchMadeUpSounds: Bool = true
    ) {
        self.places = places
        self.chimeSet = chimeSet
        self.fallbackFileName = fallbackFileName
        self.labels = labels
        self.catalogURL = catalogURL
        self.generalWhenToFire = generalWhenToFire
        self.previewFloorEvent = previewFloorEvent
        self.previewFloorRule = previewFloorRule
        self.soundsKept = soundsKept
        self.loudnessCurve = loudnessCurve
        self.outputLevel = outputLevel
        self.pitchMadeUpSounds = pitchMadeUpSounds
    }
}
