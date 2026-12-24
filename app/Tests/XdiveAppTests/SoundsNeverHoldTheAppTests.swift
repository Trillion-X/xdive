import AVFoundation
import ScreenLookMacChrome
import XCTest

/// macOS does part of its sound work on worker threads. While all of them are busy, no sound may wait for one on the main
/// thread, because the whole app would stand still. XCTest runs this alone, so it may keep every worker busy.
final class SoundsNeverHoldTheAppTests: XCTestCase {
    @MainActor func testNoSoundWaitsForAFreeWorker() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("quiet-sound-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let quiet = folder.appendingPathComponent("quiet.wav")
        try Self.writeSilence(to: quiet)
        let player = SoundPlayer(settings: SoundPlayerSettings(
            places: SoundPlaces(root: folder, customFolder: folder, packsFolder: folder, scans: []), chimeSet: "voice", fallbackFileName: ""))
        func play() -> Bool { player.previewSound(uri: quiet.path, volume: 1, masterVolume: 1).played }
        guard play() else { throw XCTSkip("There is no sound output here.") }

        let gate = DispatchSemaphore(value: 0), workers = 2 * ProcessInfo.processInfo.activeProcessorCount
        @Sendable func letGo() { for _ in 0..<workers { gate.signal() } }
        for _ in 0..<workers { Task.detached { Self.hold(gate) } }
        defer { letGo() }
        Thread.detachNewThread { Thread.sleep(forTimeInterval: 10); letGo() }  // so a player that waits is late, not stuck for ever

        // Five sounds fit. Each one after that cuts off the oldest.
        var began = Date()
        for _ in 0..<8 {
            RunLoop.main.run(until: Date().addingTimeInterval(0.06))
            XCTAssertTrue(play())
        }
        XCTAssertLessThan(-began.timeIntervalSinceNow, 5, "a sound waited for a free worker to cut off another one")
        began = Date()
        player.selectOutputDevice(uid: "")  // as when the output changes: everything stops first
        XCTAssertLessThan(-began.timeIntervalSinceNow, 5, "stopping every sound waited for a free worker")
    }

    private static func hold(_ gate: DispatchSemaphore) { gate.wait() }

    private static func writeSilence(to file: URL) throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1_920))  // 40 ms, all zero
        buffer.frameLength = buffer.frameCapacity
        try AVAudioFile(forWriting: file, settings: format.settings).write(from: buffer)
    }
}
