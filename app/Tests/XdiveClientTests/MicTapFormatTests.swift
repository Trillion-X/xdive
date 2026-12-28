import AVFoundation
import Testing
@testable import XdiveClient

/// Public #1207: a 48 kHz USB mic with a 44.1 kHz output device. The tap was
/// installed with the node's output format (44.1 kHz), the hardware ran at
/// 48 kHz, and installTap raised "format mismatch". Synthetic formats only:
/// no audio device, tap or permission prompt.
@Suite struct MicTapFormatTests {
    func format(_ rate: Double, _ channels: AVAudioChannelCount) throws -> AVAudioFormat {
        try #require(AVAudioFormat(standardFormatWithSampleRate: rate, channels: channels))
    }

    @Test func theTapUsesTheInputHardwareFormat() throws {
        let hardware = try format(48_000, 1)
        let tap = try #require(MicStreamer.tapFormat(hardware: hardware))
        #expect(tap.sampleRate == 48_000)
        #expect(tap == hardware)
    }

    /// macOS ended the whole app here ("Input HW format is invalid"): no format of ours helps when the hardware has none.
    @Test func withoutAWorkingMicrophoneThereIsNoTap() {
        #expect(MicStreamer.tapFormat(hardware: AVAudioFormat()) == nil)
    }

    /// The chosen format feeds the converter: 48 kHz hardware PCM still
    /// comes out as 24 kHz mono PCM16.
    @Test(arguments: [44_100.0, 48_000.0, 96_000.0])
    func theConverterTakesTheHardwareRate(_ rate: Double) throws {
        let hardware = try format(rate, 1)
        let tap = try #require(MicStreamer.tapFormat(hardware: hardware))
        let input = try #require(AVAudioPCMBuffer(pcmFormat: tap, frameCapacity: AVAudioFrameCount(rate / 10)))
        input.frameLength = input.frameCapacity
        let data = try #require(input.floatChannelData)
        for i in 0..<Int(input.frameLength) { data[0][i] = 0.25 * sin(2 * .pi * 440 * Float(i) / Float(rate)) }
        let samples = try #require(PCMConverter(from: tap)).convert(input)
        #expect(samples.count >= 960)  // at least one 40 ms packet at 24 kHz
        #expect(AudioLevel.rms(samples) > 0.1)
    }

    @Test func voiceProcessingPolicyTriesVpioFirstAndFallsBackCleanly() {
        let aec = VoiceProcessingPolicy.aec
        #expect(aec.attempts(hasExplicitDevice: false, isBluetoothRoute: false) == [.voiceProcessingIO, .plainSystemDefault])
        #expect(aec.attempts(hasExplicitDevice: true, isBluetoothRoute: false) == [.voiceProcessingIO, .plainPinnedDevice, .plainSystemDefault])
        // Bluetooth routes skip VPIO so macOS never downgrades headphones to HFP/SCO.
        #expect(aec.attempts(hasExplicitDevice: false, isBluetoothRoute: true) == [.plainSystemDefault])
        #expect(aec.attempts(hasExplicitDevice: true, isBluetoothRoute: true) == [.plainPinnedDevice, .plainSystemDefault])
        // A Mac without speakers has no echo to take out.
        #expect(aec.attempts(hasExplicitDevice: false, isBluetoothRoute: false, hasSpeakers: false) == [.plainSystemDefault])
        // Plain policy skips VPIO altogether.
        #expect(VoiceProcessingPolicy.plain.attempts(hasExplicitDevice: false, isBluetoothRoute: false) == [.plainSystemDefault])
        // Backend IDs match `tools/tell-our-own-voice-from-what-was-heard/read-data/echo-suppression.json` verbatim.
        #expect(VoiceProcessingPolicy.StartRung.voiceProcessingIO.backendName == "voice-processing-io")
        #expect(VoiceProcessingPolicy.StartRung.plainSystemDefault.backendName == "software-ducking-only")
        // Phase 2.4: advancedDucking MUST default to false so Apple VPIO keeps hardware AEC active
        // without aggressively ducking Kokoro :8179 playback by 10-15 dB while the mic is open.
        #expect(aec.echoCancel == true)
        #expect(aec.advancedDucking == false)
        #expect(aec.agc == true)
        #expect(aec.bypass == false)
        #expect(VoiceProcessingPolicy().advancedDucking == false)
    }
}
