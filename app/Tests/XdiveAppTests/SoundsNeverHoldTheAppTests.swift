import AVFoundation
import CoreAudio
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

    /// Headphones that are pulled out while the main thread is busy: macOS tells everybody who listens, one after the other, and
    /// waits for each. If xDive answered on the main thread, whoever comes after it would hear nothing until that is free, and a
    /// main thread that changes the output just then would never be free again.
    @MainActor func testAnOutputThatGoesAwayNeverWaitsForTheMainThread() throws {
        var output = AudioDeviceID(0), size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var which = Self.address(kAudioHardwarePropertyDefaultOutputDevice)
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &which, 0, nil, &size, &output)
        var name: Unmanaged<CFString>?
        size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        which = Self.address(kAudioDevicePropertyDeviceUID)
        guard output != 0, AudioObjectGetPropertyData(output, &which, 0, nil, &size, &name) == noErr,
              let speaker = name?.takeRetainedValue() else { throw XCTSkip("There is no sound output here.") }

        // An output only this test can see, made of the real one.
        let uid = "made-up-\(UUID().uuidString)"
        var madeUp = AudioDeviceID(0)
        let made: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Made-up headphones", kAudioAggregateDeviceUIDKey: uid, kAudioAggregateDeviceIsPrivateKey: 1,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: speaker]],
        ]
        guard AudioHardwareCreateAggregateDevice(made as CFDictionary, &madeUp) == noErr else { throw XCTSkip("No made-up output here.") }
        let gone = madeUp
        let folder = FileManager.default.temporaryDirectory
        let player = SoundPlayer(settings: SoundPlayerSettings(
            places: SoundPlaces(root: folder, customFolder: folder, packsFolder: folder, scans: []), chimeSet: "voice", fallbackFileName: ""))
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        player.selectOutputDevice(uid: uid)

        let heard = DispatchSemaphore(value: 0)
        var alive = Self.address(kAudioDevicePropertyDeviceIsAlive)
        AudioObjectAddPropertyListenerBlock(gone, &alive, DispatchQueue(label: "whoever comes after")) { _, _ in heard.signal() }
        Thread.detachNewThread { AudioHardwareDestroyAggregateDevice(gone) }
        XCTAssertEqual(heard.wait(timeout: .now() + 3), .success, "macOS waited for the main thread")
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        player.selectOutputDevice(uid: "")
    }

    private static func address(_ what: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: what, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }

    private static func hold(_ gate: DispatchSemaphore) { gate.wait() }

    private static func writeSilence(to file: URL) throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1_920))  // 40 ms, all zero
        buffer.frameLength = buffer.frameCapacity
        try AVAudioFile(forWriting: file, settings: format.settings).write(from: buffer)
    }
}
