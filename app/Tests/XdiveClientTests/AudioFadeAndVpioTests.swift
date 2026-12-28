import AudioToolbox
import AVFoundation
import CoreAudio
import Foundation
import Testing
@testable import XdiveClient

@Suite struct AudioFadeAndVpioTests {
    @Test func cubicBezierFadeOutRampsMonotonicallyFromOneToZeroOver55MsWithZeroHardDiscontinuity() throws {
        let env = AudioFadeEnvelope.defaultInterrupt
        #expect(env.durationMs == 55.0)

        let sampleRate = 24_000.0
        let expectedSamples = env.sampleCount(at: sampleRate)
        #expect(expectedSamples == 1320) // 55 ms at 24 kHz

        let curve = env.gainCurve(sampleCount: expectedSamples)
        #expect(curve.count == expectedSamples)
        #expect(abs(curve.first! - 1.0) < 1e-6)
        #expect(abs(curve.last! - 0.0) < 1e-6)

        // Strictly monotonically non-increasing with zero hard step discontinuity.
        var maxStep: Float = 0.0
        for i in 1..<curve.count {
            #expect(curve[i] <= curve[i - 1], "fade curve must decrease monotonically at sample \(i)")
            let step = curve[i - 1] - curve[i]
            if step > maxStep { maxStep = step }
        }
        #expect(maxStep < 0.003, "expected smooth cubic-Bezier step < 0.003 per sample, got \(maxStep)")
        // Ease-out cubic tail approaches zero slope at the end (no click/pop on stop).
        let finalTailStep = curve[curve.count - 2] - curve[curve.count - 1]
        #expect(finalTailStep < 1e-5, "expected near-zero tail slope, got \(finalTailStep)")

        // Float32 PCM fade leaves leading samples intact and smoothly fades the last 55 ms to 0.
        var floatPCM = [Float](repeating: 0.8, count: 2000)
        env.applyFadeOut(to: &floatPCM, sampleRate: sampleRate)
        #expect(abs(floatPCM[0] - 0.8) < 1e-6)
        #expect(abs(floatPCM[2000 - expectedSamples] - 0.8) < 1e-5)
        #expect(abs(floatPCM.last! - 0.0) < 1e-6)

        // Int16 PCM fade smoothly ramps tail to 0 with no overflow or discontinuity.
        var int16PCM = [Int16](repeating: 16_000, count: expectedSamples)
        env.applyFadeOut(to: &int16PCM, sampleRate: sampleRate)
        #expect(int16PCM.first == 16_000)
        #expect(int16PCM.last == 0)
        for i in 1..<int16PCM.count {
            #expect(int16PCM[i] <= int16PCM[i - 1])
        }

        // AVAudioPCMBuffer fade applies cleanly across frames.
        let fmt = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false))
        let buf = try #require(AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(expectedSamples)))
        buf.frameLength = AVAudioFrameCount(expectedSamples)
        let ch = try #require(buf.floatChannelData?[0])
        for i in 0..<expectedSamples { ch[i] = 1.0 }
        env.applyFadeOut(to: buf)
        #expect(abs(ch[0] - 1.0) < 1e-6)
        #expect(abs(ch[expectedSamples - 1] - 0.0) < 1e-6)
    }

    @Test func theEchoFilterPlaysAtTheRateItHears() {
        let engine = AVAudioEngine()
        for rate in [48_000.0, 24_000, 44_100] {
            MicStreamer.plays(engine, at: rate)
            #expect(engine.mainMixerNode.outputFormat(forBus: 0).sampleRate == rate)
            #expect(engine.outputNode.inputFormat(forBus: 0).sampleRate == rate)
        }
    }

    /// Speakers that aren't there, so nothing sounds and nothing opens.
    private func engine(speakers: AVAudioChannelCount) throws -> AVAudioEngine {
        let engine = AVAudioEngine()
        let layout = try #require(AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | speakers))
        let format = speakers > 2 ? AVAudioFormat(standardFormatWithSampleRate: 44_100, channelLayout: layout)
            : try #require(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: speakers))
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 512)
        return engine
    }

    @Test(arguments: [1, 2, 8] as [AVAudioChannelCount])
    func oneSpeakerGetsOneChannelAndManyGetTwo(speakers: AVAudioChannelCount) throws {
        let engine = try self.engine(speakers: speakers)
        MicStreamer.plays(engine, at: 48_000)
        let plays = engine.outputNode.inputFormat(forBus: 0)
        #expect(plays.channelCount == min(speakers, 2) && plays.sampleRate == 48_000)
        try engine.start()
    }

    @Test func afterAStopTheNextStartGetsANewEngine() throws {
        let mic = MicStreamer(), old = try engine(speakers: 2)
        mic.engine = old
        MicStreamer.plays(old, at: 48_000)
        mic.letGoOfEngine()
        #expect(mic.engine !== old)
    }

    @Test func vpioAudioProtectionDisablesAdvancedDuckingAndProtectsSystemAndObsAudio() {
        let policy = VoiceProcessingPolicy.aec
        let protection = policy.protectionConfig

        // Never enable advanced ducking or hijack YouTube/OBS/music system audio.
        #expect(policy.advancedDucking == false)
        #expect(protection.enableAdvancedDucking == false)
        if #available(macOS 14.0, *) {
            #expect(protection.duckingLevelRaw == AUVoiceIOOtherAudioDuckingLevel.min.rawValue)
        } else {
            #expect(protection.duckingLevelRaw == 10)
        }
        #expect(protection.muteProcessedUplink == false)
        #expect(protection.zeroEngineOutputMixerVolume == true)
        #expect(protection.skipVpioOnVirtualOrAggregateRoutes == true)

        // Virtual / aggregate broadcast routes (OBS, BlackHole, Loopback) skip VPIO cleanly
        // so macOS HAL never re-clocks or steals system/stream audio.
        #expect(MicStreamer.isVirtualOrAggregateTransport(kAudioDeviceTransportTypeVirtual) == true)
        #expect(MicStreamer.isVirtualOrAggregateTransport(kAudioDeviceTransportTypeAggregate) == true)
        #expect(MicStreamer.isVirtualOrAggregateTransport(kAudioDeviceTransportTypeBuiltIn) == false)

        let virtualRungs = policy.attempts(
            hasExplicitDevice: true,
            isBluetoothRoute: false,
            isVirtualOrBroadcastRoute: true
        )
        #expect(virtualRungs == [.plainPinnedDevice, .plainSystemDefault])
        #expect(!virtualRungs.contains(.voiceProcessingIO))

        // Standard built-in hardware route still enables VPIO AEC first.
        let builtinRungs = policy.attempts(
            hasExplicitDevice: false,
            isBluetoothRoute: false,
            isVirtualOrBroadcastRoute: false
        )
        #expect(builtinRungs == [.voiceProcessingIO, .plainSystemDefault])
    }
}
