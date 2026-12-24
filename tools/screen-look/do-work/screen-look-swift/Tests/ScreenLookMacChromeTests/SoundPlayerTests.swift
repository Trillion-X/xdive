// SoundPlayerTests: the sound player's pure parts. No audio engine is started and nothing is played: samples are
// computed in memory and checked against hashes captured from the two apps before the change.

import Foundation
import XCTest
@testable import ScreenLookMacChrome

final class SoundPlayerTests: XCTestCase {
    private static let here = URL(fileURLWithPath: #filePath).deletingLastPathComponent()

    private static let catalogURL = here
        .appendingPathComponent("../../../../../capture-and-play-live-audio/read-data/sound-design-catalog.json")
        .standardizedFileURL

    private static let quietCasesURL = here
        .appendingPathComponent("../../../../../route-alerts-and-chimes/test/quiet-hours-cases.json")
        .standardizedFileURL

    private func loadCatalog() throws -> SoundCatalog {
        try SoundCatalog.load(from: Self.catalogURL)
    }

    private func makeTempFolder(_ name: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("SoundPlayerTests-\(UUID().uuidString)-\(name)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func touch(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: url.path, contents: Data(repeating: 1, count: 64))
    }

    // MARK: Hashes

    /// FNV-1a over bytes, written as hex the way the capture printed it.
    private func fnv(_ bytes: [UInt8]) -> String {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        for b in bytes {
            h ^= UInt64(b)
            h = h &* 0x100_0000_01b3
        }
        return String(h, radix: 16)
    }

    /// The first app's samples as the first app's buffers held them: 32-bit floats, channel by channel.
    private func floatHash(_ samples: SoundSamples) -> String {
        var bytes: [UInt8] = []
        for channel in samples.channels {
            for value in channel {
                withUnsafeBytes(of: value.bitPattern.littleEndian) { bytes.append(contentsOf: $0) }
            }
        }
        return fnv(bytes)
    }

    /// The second app's samples as the second app's WAV payload held them: 16-bit little-endian steps.
    private func pcm16Hash(_ samples: SoundSamples) -> (bytes: Int, hash: String) {
        var bytes: [UInt8] = []
        for value in samples.channels[0] {
            let step = Int16((value * 32767).rounded())
            withUnsafeBytes(of: step.littleEndian) { bytes.append(contentsOf: $0) }
        }
        return (bytes.count, fnv(bytes))
    }

    // MARK: Catalog

    func testCatalogCarriesTheFileKindsPacksAndDefaults() throws {
        let catalog = try loadCatalog()
        XCTAssertEqual(catalog.fileKinds, ["wav", "mp3", "aiff", "m4a", "caf", "aif"], "the six file kinds, in this order")
        XCTAssertEqual(catalog.defaultPack, "crisp-glass")
        XCTAssertEqual(catalog.defaultSound, "chime:soft-marimba")
        XCTAssertEqual(catalog.defaultRule, "when_chat_closed")
        XCTAssertEqual(catalog.pack("soft-tactile")?.pitchShift ?? 0, 0.72, accuracy: 0.0001)
        XCTAssertEqual(catalog.pack("retro-synth")?.pitchShift ?? 0, 1.08, accuracy: 0.0001)
        XCTAssertEqual(catalog.pack("crisp-glass")?.pitchShift ?? 0, 1.0, accuracy: 0.0001)
        XCTAssertEqual(catalog.set("stream")?.presets.filter(\.listed).count, 6, "the first app lists six presets")
        XCTAssertEqual(catalog.set("voice")?.presets.count, 7, "the second app plays seven chime presets")
        XCTAssertEqual(catalog.set("stream")?.profile.sampleRate, 48_000)
        XCTAssertEqual(catalog.set("voice")?.profile.sampleRate, 24_000)
        XCTAssertEqual(catalog.set("voice")?.profile.level ?? 0, 0.55, accuracy: 0.0001)
        XCTAssertEqual(catalog.set("voice")?.eventProfile.level ?? 0, 0.52, accuracy: 0.0001)
    }

    func testCatalogFailureNamesWhatIsMissing() {
        let bad = Data(#"{"user_drop_in_contract": {"supported_extensions": []}}"#.utf8)
        XCTAssertThrowsError(try SoundCatalog(json: bad)) { error in
            XCTAssertEqual(error as? SoundCatalogError, .missing(key: "default_pack in user_drop_in_contract"))
        }
    }

    // MARK: Which file wins

    func testWhichFileWins() throws {
        let folder = try makeTempFolder("wins")
        let root = folder.appendingPathComponent("person", isDirectory: true)
        let shared = folder.appendingPathComponent("shared", isDirectory: true)
        let explicit = folder.appendingPathComponent("explicit.wav")
        try touch(explicit)
        try touch(root.appendingPathComponent("chat.message.wav"))
        try touch(shared.appendingPathComponent("crisp-glass/chat.message.wav"))
        try touch(shared.appendingPathComponent("crisp-glass/coordinator.reply.wav"))
        let places = SoundPlaces(root: root, customFolder: root.appendingPathComponent("custom"), packsFolder: nil, scans: [])
        let kinds = try loadCatalog().fileKinds

        func plan(uri: String) -> [SoundPlanStep] {
            SoundFiles.plan(
                eventId: "chat.message", uri: uri, presetURI: nil, pack: "crisp-glass", defaultPack: "crisp-glass",
                places: places, sharedPackRoots: [shared], fallbackFileName: "coordinator.reply", kinds: kinds
            )
        }

        // An explicit file the rule names beats the person's own file for the event
        XCTAssertEqual(plan(uri: explicit.path).first, .explicitFile(explicit))
        // With no named sound, the person's own <event>.<ext> wins over the pack
        XCTAssertEqual(plan(uri: "").first, .eventFile(root.appendingPathComponent("chat.message.wav")))
        // Without the person's file, the pack's file wins over the fallback file
        try FileManager.default.removeItem(at: root.appendingPathComponent("chat.message.wav"))
        XCTAssertEqual(plan(uri: "").first, .packFile(shared.appendingPathComponent("crisp-glass/chat.message.wav")))
        // The last resort is always made-up notes for the event
        XCTAssertEqual(plan(uri: "").last, .madeUp(event: "chat.message"))
    }

    func testStemVariantsAndFileKindOrder() throws {
        let folder = try makeTempFolder("stems")
        let root = folder.appendingPathComponent("person", isDirectory: true)
        try touch(root.appendingPathComponent("chat_message.wav"))
        try touch(root.appendingPathComponent("chat.message.caf"))
        try touch(root.appendingPathComponent("chat.message.mp3"))
        try touch(root.appendingPathComponent("chat.message.aif"))
        let kinds = try loadCatalog().fileKinds

        XCTAssertEqual(SoundFiles.candidateStems(for: "chat.message"), ["chat.message", "chat_message", "chat-message"])
        // The stem is tried before the kind: chat.message.mp3 is looked for before chat_message.wav
        XCTAssertEqual(SoundFiles.find(stems: SoundFiles.candidateStems(for: "chat.message"), in: root, kinds: kinds)?.lastPathComponent,
                       "chat.message.mp3")
        // .aif is one of the kinds, so an .aif file is found (the other app took these before)
        XCTAssertNil(SoundFiles.find(stems: ["chat.message"], in: root.appendingPathComponent("nowhere"), kinds: kinds))
        XCTAssertTrue(SoundFiles.audioFiles(in: root, kinds: kinds).map(\.lastPathComponent).contains("chat.message.aif"))
    }

    func testPackFallbackUsesTheActivePackThenTheDefaultPack() throws {
        let folder = try makeTempFolder("fallback")
        let shared = folder.appendingPathComponent("shared", isDirectory: true)
        try touch(shared.appendingPathComponent("crisp-glass/coordinator.reply.wav"))
        let places = SoundPlaces(root: folder, customFolder: folder, packsFolder: nil, scans: [])
        let kinds = try loadCatalog().fileKinds

        func fallback(pack: String) -> SoundPlanStep? {
            SoundFiles.plan(
                eventId: "agent.error", uri: "", presetURI: nil, pack: pack, defaultPack: "crisp-glass",
                places: places, sharedPackRoots: [shared], fallbackFileName: "coordinator.reply", kinds: kinds
            ).first { if case .fallbackFile = $0 { return true } else { return false } }
        }

        // The soft-tactile pack has no file: the default pack's fallback is used, and labelled with that pack
        XCTAssertEqual(fallback(pack: "soft-tactile"),
                       .fallbackFile(shared.appendingPathComponent("crisp-glass/coordinator.reply.wav"), pack: "crisp-glass"))
        // With its own fallback file, the active pack wins
        try touch(shared.appendingPathComponent("soft-tactile/coordinator.reply.wav"))
        XCTAssertEqual(fallback(pack: "soft-tactile"),
                       .fallbackFile(shared.appendingPathComponent("soft-tactile/coordinator.reply.wav"), pack: "soft-tactile"))
        // No fallback name means no fallback step at all
        let none = SoundFiles.plan(
            eventId: "agent.error", uri: "", presetURI: nil, pack: "soft-tactile", defaultPack: "crisp-glass",
            places: places, sharedPackRoots: [shared], fallbackFileName: "", kinds: kinds
        )
        XCTAssertFalse(none.contains { if case .fallbackFile = $0 { return true } else { return false } })
    }

    func testUnknownSoundFallsBackToMadeUpNotes() throws {
        let catalog = try loadCatalog()
        let stream = try XCTUnwrap(catalog.set("stream"))
        XCTAssertNil(catalog.presetURI(for: "chime:not-a-preset", in: stream))
        let folder = try makeTempFolder("unknown")
        let places = SoundPlaces(root: folder, customFolder: folder, packsFolder: nil, scans: [])
        let steps = SoundFiles.plan(
            eventId: "chat.message", uri: "chime:not-a-preset", presetURI: nil, pack: "crisp-glass", defaultPack: "crisp-glass",
            places: places, sharedPackRoots: [], fallbackFileName: "", kinds: catalog.fileKinds
        )
        XCTAssertEqual(steps, [.madeUp(event: "chat.message")], "an unknown chime is not a file, so only made-up notes remain")
        // Water Drop is the first app's old name for Crisp Drop
        XCTAssertEqual(catalog.presetURI(for: "chime:water-drop", in: stream), "chime:crisp-drop")
        // An unknown rule is closed
        let closed = SoundRule(id: "nope", label: "nope", predicate: "false")
        XCTAssertEqual(SoundGate.hold(SoundRequest(eventId: "x", volume: 0.5, masterVolume: 0.5), pack: "crisp-glass", rule: closed),
                       .ruleClosed(label: "nope"))
    }

    // MARK: Made-up notes give the same samples as before

    /// Hashes captured from the two apps before the change: the first app's buffers (frames and float hash) and the
    /// second app's WAV payloads (bytes and hash). Made-up notes must keep these exactly.
    private static let firstAppPresets: [(uri: String, frames: Int, hash: String)] = [
        ("chime:soft-marimba", 11184, "a9f62b6753f7ad15"),
        ("chime:gentle-bell", 10560, "414638589b360499"),
        ("chime:crisp-drop", 5616, "96a7b67eacf620cd"),
        ("chime:subtle-tick", 2448, "ca5de4082c246695"),
        ("chime:warm-chord", 15312, "83d51793481e5b05"),
        ("chime:sonar-ping", 14160, "bf1d90d3746245cd"),
        ("chime:low-pulse", 10896, "a3d71199ceec4bad"),
        ("chime:rising-third", 9840, "486568c01d018a3d"),
        ("chime:wood-knock", 7440, "a43743ce9f05761"),
    ]

    private static let voiceChimes: [(uri: String, bytes: Int, hash: String)] = [
        ("chime:gentle-bell", 9120, "90d52bcb1f8d8a39"),
        ("chime:low-pulse", 9936, "28d7f78d643fe920"),
        ("chime:rising-third", 8880, "c85fcdf8d0968a52"),
        ("chime:soft-marimba", 9744, "4599e333c22f78e1"),
        ("chime:subtle-tick", 1296, "3189cde3525a71a6"),
        ("chime:water-drop", 4320, "72296c90830e7a42"),
        ("chime:wood-knock", 6480, "2fae2a370645c457"),
    ]

    private static let voiceEvents: [String] = [
        "coordinator.reply", "coordinator.thinking", "decision.needs_you", "agent.finished", "agent.error",
        "voice.sent", "sticker.placed", "handoff.between_ais", "party.knock", "drop.arrived",
    ]

    /// pack -> event -> (bytes, hash), in the order of `voiceEvents`.
    private static let voiceEventHashes: [String: [(bytes: Int, hash: String)]] = [
        "crisp-glass": [
            (22800, "34f7d34d091e900"), (5232, "ab9df1e7917f1d84"), (28560, "253ccf81262ccdcb"), (28560, "f4ff20aa40005b6c"),
            (26160, "189d951c369689be"), (9840, "3b84132f72adcaf2"), (9360, "d47f4fc3967487a4"), (17520, "7c1e015944dac909"),
            (19248, "f8d1692024edffdd"), (19248, "f8d1692024edffdd"),
        ],
        "soft-tactile": [
            (22800, "a20a250ad187bf29"), (5232, "472cba1a13730c5c"), (28560, "3e766e0139444c48"), (28560, "908fa1a5bcbeadbe"),
            (26160, "45cbec73e4a12600"), (9840, "c47784808993a9d0"), (9360, "261ce90e466b7da7"), (17520, "af6e31cc06679ab8"),
            (19248, "6726eec487fa7132"), (19248, "6726eec487fa7132"),
        ],
        "retro-synth": [
            (22800, "4027f6aceb26d28c"), (5232, "97160273d9ae043d"), (28560, "7b7bd4b3c2c16e9d"), (28560, "15a4c40a39cfbd30"),
            (26160, "6cb468dcaebb825a"), (9840, "2d6a301bc42b7b37"), (9360, "bc9c0c0e64373ef0"), (17520, "3291f48f9cbbc6f1"),
            (19248, "76141e60a2407fbe"), (19248, "76141e60a2407fbe"),
        ],
    ]

    func testFirstAppPresetsGiveTheSameSamplesAsBefore() throws {
        let catalog = try loadCatalog()
        let set = try XCTUnwrap(catalog.set("stream"))
        for expected in Self.firstAppPresets {
            let preset = try XCTUnwrap(set.presets.first { $0.uri == expected.uri }, expected.uri)
            let samples = SoundMaker.samples(notes: preset.notes, profile: set.profile)
            XCTAssertEqual(samples.frameCount, expected.frames, "frames for \(expected.uri)")
            XCTAssertEqual(samples.channels.count, 2, "stereo, as before")
            XCTAssertEqual(floatHash(samples), expected.hash, "samples for \(expected.uri)")
        }
    }

    func testSecondAppChimesGiveTheSameSamplesAsBefore() throws {
        let catalog = try loadCatalog()
        let set = try XCTUnwrap(catalog.set("voice"))
        for expected in Self.voiceChimes {
            let preset = try XCTUnwrap(set.presets.first { $0.uri == expected.uri }, expected.uri)
            let result = pcm16Hash(SoundMaker.samples(notes: preset.notes, profile: set.profile))
            XCTAssertEqual(result.bytes, expected.bytes, "bytes for \(expected.uri)")
            XCTAssertEqual(result.hash, expected.hash, "samples for \(expected.uri)")
        }
    }

    func testSecondAppMadeUpEventNotesGiveTheSameSamplesAsBeforeInEveryPack() throws {
        let catalog = try loadCatalog()
        let set = try XCTUnwrap(catalog.set("voice"))
        for (pack, expectedRows) in Self.voiceEventHashes {
            for (index, event) in Self.voiceEvents.enumerated() {
                let made = try XCTUnwrap(catalog.madeUpNotes(eventId: event, in: set, packId: pack), "\(pack) \(event)")
                let result = pcm16Hash(SoundMaker.samples(notes: made.notes, profile: set.eventProfile))
                XCTAssertEqual(result.bytes, expectedRows[index].bytes, "bytes for \(pack) \(event)")
                XCTAssertEqual(result.hash, expectedRows[index].hash, "samples for \(pack) \(event)")
            }
        }
    }

    // MARK: Volume and pitch

    func testVolumeCurveAndPreviewFloors() {
        XCTAssertEqual(SoundLevels.gain(master: 0.78, rule: 0.85), Float(pow(0.78 * 0.85, 1.8)), accuracy: 0.000001)
        XCTAssertEqual(SoundLevels.gain(master: 2.0, rule: -1.0), 0, "inputs are clamped to 0...1")
        XCTAssertEqual(SoundLevels.previewVolume(0.05, floor: 0.18), 0.18, accuracy: 0.0001, "the event preview is raised to its floor")
        XCTAssertEqual(SoundLevels.previewVolume(0.05, floor: 0.25), 0.25, accuracy: 0.0001, "the rule preview is raised to its floor")
        XCTAssertEqual(SoundLevels.previewVolume(0.6, floor: 0.25), 0.6, accuracy: 0.0001, "a louder volume is kept")
        XCTAssertEqual(SoundLevels.previewVolume(0.05, floor: 0), 0.05, accuracy: 0.0001, "the first app has no floor")
    }

    func testPitchMovesEveryFrequencyAndALevelOfOneLeavesThemAlone() throws {
        let note = SoundNote(freqHz: 440, freqEndHz: 880, startMs: 0, durationMs: 100, gain: 0.5)
        let moved = SoundMaker.pitched([note], by: 0.72)
        XCTAssertEqual(moved[0].freqHz, 440 * 0.72, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(moved[0].freqEndHz), 880 * 0.72, accuracy: 0.0001)
        XCTAssertEqual(SoundMaker.pitched([note], by: 1.0), [note])

        let catalog = try loadCatalog()
        let voice = try XCTUnwrap(catalog.set("voice"))
        let shifted = try XCTUnwrap(catalog.madeUpNotes(eventId: "coordinator.reply", in: voice, packId: "soft-tactile"))
        XCTAssertEqual(shifted.notes[0].freqHz, 587.33 * 0.72, accuracy: 0.0001, "soft-tactile's pitch applies to made-up notes")
        let plain = try XCTUnwrap(catalog.madeUpNotes(eventId: "coordinator.reply", in: voice, packId: "crisp-glass"))
        XCTAssertEqual(plain.notes[0].freqHz, 587.33, accuracy: 0.0001)
        let unpitched = try XCTUnwrap(catalog.madeUpNotes(eventId: "coordinator.reply", in: voice, packId: "soft-tactile", pitched: false))
        XCTAssertEqual(unpitched.notes[0].freqHz, 587.33, accuracy: 0.0001, "pitchMadeUpSounds false keeps made-up notes at pitch 1.0")
    }

    func testOutputStaysInsideItsCeilings() throws {
        let loud = [SoundNote(freqHz: 440, startMs: 0, durationMs: 200, gain: 4.0, harmonics: [SoundHarmonic(ratio: 2, gain: 1)])]
        let catalog = try loadCatalog()
        let stream = try XCTUnwrap(catalog.set("stream"))
        let voice = try XCTUnwrap(catalog.set("voice"))
        let streamPeak = SoundMaker.samples(notes: loud, profile: stream.profile).channels.flatMap { $0 }.map { abs($0) }.max() ?? 0
        XCTAssertLessThanOrEqual(streamPeak, 0.78 + 0.0001, "the first app's peak ceiling")
        let voicePeak = SoundMaker.samples(notes: loud, profile: voice.profile).channels[0].map { abs($0) }.max() ?? 0
        XCTAssertLessThanOrEqual(voicePeak, 0.98 + 0.001, "the second app's clamp")
    }

    // MARK: Held back, and why

    func testHeldBackReasons() throws {
        let catalog = try loadCatalog()
        let anyRule = try XCTUnwrap(catalog.rule("always"))
        let openRule = SoundRule(id: "open", label: "Open", predicate: "!do not disturb")
        func request(master: Bool = true, masterVolume: Double = 0.78, volume: Double = 0.85, uri: String = "",
                     speech: String? = nil, open: Set<String> = [], quiet: [QuietHoursRow] = [], bypass: Bool = false) -> SoundRequest {
            SoundRequest(eventId: "chat.message", uri: uri, volume: volume, masterVolume: masterVolume, ttsText: speech,
                         masterEnabled: master, openStates: open, quietHours: quiet, bypassPanicMute: bypass,
                         now: Date(timeIntervalSince1970: 1_798_000_000), calendar: Self.calendar("America/Toronto"))
        }

        XCTAssertEqual(SoundGate.hold(request(master: false), pack: "crisp-glass", rule: anyRule), .muted)
        XCTAssertEqual(SoundGate.hold(request(), pack: "crisp-glass", rule: anyRule, panicMuted: true), .muted, "panic mute holds every request")
        XCTAssertEqual(SoundGate.hold(request(masterVolume: 0), pack: "crisp-glass", rule: anyRule), .muted)
        XCTAssertEqual(SoundGate.hold(request(volume: 0), pack: "crisp-glass", rule: anyRule), .muted)
        XCTAssertEqual(SoundGate.hold(request(), pack: "silent", rule: anyRule), .muted)
        XCTAssertEqual(SoundGate.hold(request(uri: "silent"), pack: "crisp-glass", rule: anyRule), .silentSound)
        XCTAssertNil(SoundGate.hold(request(uri: "silent", speech: "Hello"), pack: "crisp-glass", rule: anyRule), "silent with speech still speaks")

        let night = QuietHoursRow(id: "night", label: "Night", days: [1, 2, 3, 4, 5, 6, 7], start: "22:00", end: "08:00")
        XCTAssertEqual(SoundGate.hold(request(quiet: [night]), pack: "crisp-glass", rule: anyRule), .quietHours(label: "Night"))
        // A rule with bypass_panic_mute still plays inside quiet hours
        XCTAssertNil(SoundGate.hold(request(quiet: [night], bypass: true), pack: "crisp-glass", rule: anyRule))

        XCTAssertEqual(SoundGate.hold(request(open: ["do not disturb"]), pack: "crisp-glass", rule: openRule),
                       .ruleClosed(label: "Open"))
        XCTAssertNil(SoundGate.hold(request(), pack: "crisp-glass", rule: openRule))

        XCTAssertTrue(SoundHold.quietHours(label: "Night").words.contains("Night"))
        XCTAssertTrue(SoundHold.noSpeaker(warning: "Selected headphones disconnected").words.contains("disconnected"))
    }

    func testPlainStringConditions() {
        let open: Set<String> = ["chat expanded", "app in front"]
        XCTAssertFalse(SoundOpenStates.holds("!chat expanded && !do not disturb", open: open))
        XCTAssertTrue(SoundOpenStates.holds("chat expanded && !do not disturb", open: open))
        XCTAssertTrue(SoundOpenStates.holds("menu open || app in front", open: open))
        XCTAssertFalse(SoundOpenStates.holds("menu open && app in front", open: open))
        XCTAssertTrue(SoundOpenStates.holds("!menu open", open: open), "a name the app did not report is false")
        XCTAssertTrue(SoundOpenStates.holds("(desk window open) || true", open: []))
        XCTAssertFalse(SoundOpenStates.holds("", open: open), "an empty condition never holds")
        XCTAssertTrue(SoundOpenStates.holds("CHAT EXPANDED", open: open), "names are not case sensitive")
    }

    // MARK: The chosen speaker is gone

    func testTheChosenSpeakerIsGone() {
        // The speaker is gone and the policy holds sound: nothing plays, and the reason names the headphones
        let held = SoundRoute.choose(selectedUID: "gone", selectedIsLive: false, defaultIsLive: true, failClosed: true)
        XCTAssertEqual(held, .heldBack(warning: "Selected headphones disconnected · Chimes paused (HUD active)"))
        // A fallback policy moves the sound to the system output
        let moved = SoundRoute.choose(selectedUID: "gone", selectedIsLive: false, defaultIsLive: true, failClosed: false)
        XCTAssertEqual(moved, .systemDefault(warning: "Selected audio device disconnected · Using System Default"))
        // No speaker at all
        XCTAssertEqual(SoundRoute.choose(selectedUID: "", selectedIsLive: false, defaultIsLive: false, failClosed: true),
                       .heldBack(warning: "No audio output device available · Chimes paused (HUD active)"))
        // The chosen speaker is there: it is used
        XCTAssertEqual(SoundRoute.choose(selectedUID: "here", selectedIsLive: true, defaultIsLive: true, failClosed: true), .selected)
    }

    // MARK: Five sounds at once

    func testFiveSoundsAtOnceAreAllKept() {
        XCTAssertEqual(SoundPlayerSettings(places: SoundPlaces(root: URL(fileURLWithPath: "/tmp"), customFolder: URL(fileURLWithPath: "/tmp"), packsFolder: nil, scans: []),
                                           chimeSet: "voice", fallbackFileName: "coordinator.reply", soundsKept: 9).keptSounds, 6,
                       "at most six sounds are kept")
        XCTAssertEqual(SoundPlayerSettings(places: SoundPlaces(root: URL(fileURLWithPath: "/tmp"), customFolder: URL(fileURLWithPath: "/tmp"), packsFolder: nil, scans: []),
                                           chimeSet: "voice", fallbackFileName: "coordinator.reply", soundsKept: 0).keptSounds, 1)

        // Six kept means five voices in the pool and one priority voice
        var pool = SoundVoicePool(capacity: 5)
        var claims: [SoundVoicePool.Claim] = []
        for n in 0..<5 {
            claims.append(pool.claim(gain: 0.5, now: UInt64(n)))
        }
        XCTAssertEqual(Set(claims.map(\.slot)).count, 5, "five sounds, five different voices")
        XCTAssertFalse(claims.contains(where: \.stolen), "nothing is cut while there is room")
        XCTAssertEqual(pool.activeCount, 5)
        let each = Float(0.5 / sqrt(5.0))
        for (_, volume) in pool.volumes() {
            XCTAssertEqual(volume, each, accuracy: 0.0001, "five sounds share the output as 1/sqrt(5)")
        }

        // A sixth on a full pool cuts the oldest, and a late finish from the cut sound frees nothing
        let sixth = pool.claim(gain: 0.5, now: 99)
        XCTAssertTrue(sixth.stolen)
        XCTAssertEqual(sixth.slot, claims[0].slot, "the oldest voice is the one cut")
        XCTAssertFalse(pool.finish(slot: claims[0].slot, token: claims[0].token), "the cut sound cannot free the new one")
        XCTAssertEqual(pool.activeCount, 5)
        XCTAssertTrue(pool.finish(slot: sixth.slot, token: sixth.token))
        XCTAssertEqual(pool.activeCount, 4)
    }

    // MARK: The voice

    /// Most players are never given words. macOS's voice costs a thread, and letting it go can hold the main thread.
    @MainActor
    func testAPlayerWithoutWordsMakesNoVoice() throws {
        let folder = try makeTempFolder("no-voice")
        defer { try? FileManager.default.removeItem(at: folder) }
        let player = SoundPlayer(settings: SoundPlayerSettings(
            places: SoundPlaces(root: folder, customFolder: folder, packsFolder: folder, scans: []),
            chimeSet: "voice", fallbackFileName: "", catalogURL: Self.catalogURL
        ))
        player.stopAllVoices()
        XCTAssertNil(player.speechSynthesizer)
    }

    // MARK: Quiet hours, the same cases as the rules side

    func testQuietHoursCasesSharedWithTheRulesSide() throws {
        struct Case: Decodable {
            let name: String
            let time_zone: String
            let now: String
            let rows: [QuietHoursRow]
            let expect_id: String?
        }
        struct VoiceDocument: Decodable {
            let schedules: [VoiceScheduleWindow]
        }
        struct VoiceCase: Decodable {
            let name: String
            let doc: VoiceDocument
            let expect_rows: [QuietHoursRow]
        }
        struct File: Decodable {
            let cases: [Case]
            let voice_schedule_cases: [VoiceCase]
        }
        let data = try Data(contentsOf: Self.quietCasesURL)
        let file = try JSONDecoder().decode(File.self, from: data)
        XCTAssertGreaterThan(file.cases.count, 10)
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        for testCase in file.cases {
            let date = try XCTUnwrap(formatter.date(from: testCase.now), testCase.name)
            let active = QuietHours.activeRow(in: testCase.rows, at: date, calendar: Self.calendar(testCase.time_zone))
            XCTAssertEqual(active?.id, testCase.expect_id, testCase.name)
        }
        XCTAssertEqual(file.voice_schedule_cases.count, 4)
        for voiceCase in file.voice_schedule_cases {
            XCTAssertEqual(QuietHours.rows(fromVoiceSchedules: voiceCase.doc.schedules), voiceCase.expect_rows, voiceCase.name)
        }
    }

    func testQuietHoursRowsReadTheSecondAppsJSON() throws {
        let json = Data(#"{"schedules":[{"id":"sched-night-dnd","label":"Quiet hours","days":["mon","sun"],"start_hhmm":"22:00","end_hhmm":"08:00","posture":"dnd","enabled":false},{"id":"open","days":["mon"],"start_hhmm":"09:00","end_hhmm":"10:00","posture":"open"}]}"#.utf8)
        let rows = QuietHours.rows(fromVoiceScheduleDocument: json)
        XCTAssertEqual(rows, [QuietHoursRow(id: "sched-night-dnd", label: "Quiet hours", days: [1, 7], start: "22:00", end: "08:00", enabled: false)])
        XCTAssertEqual(QuietHours.rows(fromVoiceScheduleDocument: Data("not json".utf8)), [], "bad data gives no rows")
    }

    private static func calendar(_ zone: String) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: zone) ?? TimeZone(secondsFromGMT: 0)!
        return calendar
    }
}
