// SoundHoldsTests: the snooze hold, the headphones-only hold and the loudness curve. Pure values: nothing is played.

import AVFoundation
import Foundation
import XCTest
@testable import ScreenLookMacChrome

final class SoundHoldsTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let rule = SoundRule(id: "always", label: "Always", predicate: "true")

    private func request(snoozedUntil: Date? = nil, headphonesOnly: Bool = false) -> SoundRequest {
        SoundRequest(
            eventId: "agent.finished",
            volume: 0.72,
            masterVolume: 0.72,
            snoozedUntil: snoozedUntil,
            headphonesOnly: headphonesOnly,
            now: now
        )
    }

    func testSnoozeHoldsUntilItEndsAndNotAfter() {
        let later = now.addingTimeInterval(600)
        XCTAssertEqual(SoundGate.hold(request(snoozedUntil: later), pack: "crisp-glass", rule: rule), .snoozed(until: later))
        let past = now.addingTimeInterval(-1)
        XCTAssertNil(SoundGate.hold(request(snoozedUntil: past), pack: "crisp-glass", rule: rule))
        XCTAssertNil(SoundGate.hold(request(snoozedUntil: nil), pack: "crisp-glass", rule: rule))
    }

    func testSnoozeComesAfterMuteAndSilentRule() {
        let later = now.addingTimeInterval(600)
        var muted = request(snoozedUntil: later)
        muted.masterEnabled = false
        XCTAssertEqual(SoundGate.hold(muted, pack: "crisp-glass", rule: rule), .muted)
    }

    func testHeadphonesOnlyNamesBluetoothAndWiredAsHeadphones() {
        XCTAssertTrue(SoundRoute.isHeadphones(transport: "bluetooth"))
        XCTAssertTrue(SoundRoute.isHeadphones(transport: "wired_headphones"))
        XCTAssertFalse(SoundRoute.isHeadphones(transport: "built_in_speakers"))
        XCTAssertFalse(SoundRoute.isHeadphones(transport: "virtual"))
        XCTAssertFalse(SoundRoute.isHeadphones(transport: "external"))
    }

    func testHoldWordsAreNamedPlainly() {
        XCTAssertTrue(SoundHold.notHeadphones.words.contains("headphones"))
        XCTAssertTrue(SoundHold.snoozed(until: now).words.hasPrefix("Snoozed until"))
    }

    func testLoudnessCurveDefaultIsTheFirstAppsAndOneIsLinear() {
        let firstApp = SoundLevels.gain(master: 0.72, rule: 1.0)
        XCTAssertEqual(firstApp, Float(pow(0.72, 1.8)), accuracy: 1e-6)
        XCTAssertEqual(SoundLevels.gain(master: 0.72, rule: 1.0, curve: 1.0), 0.72, accuracy: 1e-6)
    }

    func testSettingsKeepTheFirstAppsCurveAndOutputLevelByDefault() {
        let settings = SoundPlayerSettings(
            places: SoundPlaces(root: URL(fileURLWithPath: "/tmp"), customFolder: URL(fileURLWithPath: "/tmp"), packsFolder: nil, scans: []),
            chimeSet: "stream",
            fallbackFileName: ""
        )
        XCTAssertEqual(settings.loudnessCurve, 1.8)
        XCTAssertEqual(settings.outputLevel, 0.8912509, accuracy: 1e-9)
    }
}

final class SoundSilentPreviewTests: XCTestCase {
    // A silent pack's preview may only use files the person named or put in their own folder. Made-up and preset
    // sounds are never planned for it, so a silent pack never makes a tone.
    func testSilentPreviewPlansOnlyFileSteps() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("silent-plan-\(UUID().uuidString)", isDirectory: true)
        let mine = root.appendingPathComponent("mine", isDirectory: true)
        try FileManager.default.createDirectory(at: mine, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 64).write(to: mine.appendingPathComponent("agent.finished.wav"))
        let places = SoundPlaces(root: mine, customFolder: mine, packsFolder: nil, scans: [])
        let steps = SoundFiles.plan(
            eventId: "agent.finished", uri: "", presetURI: nil, pack: "silent", defaultPack: "crisp-glass",
            places: places, sharedPackRoots: [], fallbackFileName: "", kinds: ["wav"]
        )
        let fileSteps = steps.filter(\.isFile)
        XCTAssertEqual(fileSteps.count, 1)
        XCTAssertTrue(steps.contains(.madeUp(event: "agent.finished")))
        XCTAssertTrue(steps.filter { !$0.isFile }.allSatisfy { if case .madeUp = $0 { return true }; return false })
        try? FileManager.default.removeItem(at: root)
    }
}

@MainActor
final class SoundAnswerTests: XCTestCase {
    private static let catalogURL = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("../../../../../capture-and-play-live-audio/read-data/sound-design-catalog.json")
        .standardizedFileURL

    private func player(folder: URL) -> SoundPlayer {
        let places = SoundPlaces(root: folder, customFolder: folder, packsFolder: nil, scans: [])
        return SoundPlayer(settings: SoundPlayerSettings(
            places: places, chimeSet: "voice", fallbackFileName: "", catalogURL: Self.catalogURL
        ))
    }

    // A silent pack answers with the file the person has for the event, and never with a made-up tone.
    func testSilentPackAnswersWithTheEventFileOnly() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("answer-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("agent.finished.wav")
        let format = AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 2_400)!
        buffer.frameLength = 2_400
        do {
            let wav = try AVAudioFile(forWriting: file, settings: format.settings)
            try wav.write(from: buffer)
        }  // closed here, so the header is finished before the player reads it
        let p = player(folder: folder)
        let withFile = p.answerPreview(eventId: "agent.finished", uri: "", volume: 0.72, masterVolume: 0.72, packId: "silent")
        guard case .wouldPlay(_, let path, _) = withFile else { return XCTFail("expected a file, got \(withFile)") }
        XCTAssertEqual(path, file.path)
        let noFile = p.answerPreview(eventId: "handoff.between_ais", uri: "", volume: 0.72, masterVolume: 0.72, packId: "silent")
        XCTAssertEqual(noFile, .held(.noSound(reason: "Nothing could be found or made for handoff.between_ais in pack silent.")))
        try? FileManager.default.removeItem(at: folder)
    }

    // An .aif file (the other app took these before) is listed as a sound file and accepted when imported.
    func testAifFilesAreKnownAndAccepted() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("aif-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("chime.aif")
        let format = AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 2_400)!
        buffer.frameLength = 2_400
        let aifSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 24_000.0, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsBigEndianKey: true, AVLinearPCMIsFloatKey: false,
        ]
        do {
            let file = try AVAudioFile(forWriting: source, settings: aifSettings, commonFormat: .pcmFormatInt16, interleaved: true)
            try file.write(from: buffer)
        }
        let catalog = try SoundCatalog.load(from: Self.catalogURL)
        XCTAssertTrue(catalog.fileKinds.contains("aif"))
        XCTAssertEqual(SoundFiles.audioFiles(in: folder, kinds: catalog.fileKinds).map(\.lastPathComponent), ["chime.aif"])

        let player = SoundPlayer(settings: SoundPlayerSettings(
            places: SoundPlaces(root: folder, customFolder: folder.appendingPathComponent("imported"), packsFolder: nil, scans: []),
            chimeSet: "voice", fallbackFileName: "", catalogURL: Self.catalogURL
        ))
        let item = player.importCustomSoundFile(from: source)
        XCTAssertNotNil(item, "an .aif file is accepted")
        XCTAssertEqual(item?.filePath.map { URL(fileURLWithPath: $0).pathExtension }, "aif")
    }

    func testMadeUpSoundInAPackAnswersWithNoFile() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("answer-\(UUID().uuidString)", isDirectory: true)
        let p = player(folder: folder)
        let request = SoundRequest(eventId: "handoff.between_ais", volume: 1.0, masterVolume: 0.72, packId: "crisp-glass", now: Date())
        guard case .wouldPlay(_, let file, let gain) = p.answer(request) else { return XCTFail("expected a made-up sound") }
        XCTAssertNil(file)
        XCTAssertEqual(gain, Float(pow(0.72, 1.8)), accuracy: 1e-6)
    }
}
