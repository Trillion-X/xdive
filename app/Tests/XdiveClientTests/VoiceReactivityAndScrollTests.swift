import AVFoundation
import CoreGraphics
import Foundation
import SwiftUI
import Testing

@testable import XdiveClient

@Suite struct VoiceReactivityAndScrollTests {
    private static func pcmSine(hz: Double, dBFS: Double, sampleRate: Double = 24_000, samples count: Int = 960) -> [Int16] {
        let rms = pow(10.0, dBFS / 20.0)
        let peak = min(0.99, rms * 2.0.squareRoot())
        let scale = peak * 32767.0
        return (0..<count).map { i in
            let theta = 2.0 * Double.pi * hz * Double(i) / sampleRate
            return Int16(max(-32767.0, min(32767.0, sin(theta) * scale)))
        }
    }

    @Test func audioLevelCalibrationGatesBelowMinus58dBFSAndLiftsConversationalSpeechWithRealBands() {
        #expect(AudioLevel.noiseFloorDB == -58.0)
        #expect(AudioLevel.speechCeilingDB == -16.0)

        // Silence and room noise floor (< -58 dBFS) strictly return 0.0 and zero spectral bands.
        let silentPCM = [Int16](repeating: 0, count: 960)
        let floorPCM = Self.pcmSine(hz: 240, dBFS: -62.0)
        #expect(AudioLevel.level(silentPCM) == 0.0)
        #expect(AudioLevel.level(floorPCM) == 0.0)
        #expect(AudioLevel.spectralBands(silentPCM).allSatisfy { $0 == 0.0 })
        #expect(AudioLevel.spectralBands(floorPCM).allSatisfy { $0 == 0.0 })

        // Normal conversational speech (-32 dBFS) lifts sharply (>= 0.35, inside 0.35...0.90).
        let lowPitchPCM = Self.pcmSine(hz: 240, dBFS: -32.0)
        let highPitchPCM = Self.pcmSine(hz: 3500, dBFS: -32.0)
        let lowLevel = AudioLevel.level(lowPitchPCM)
        let highLevel = AudioLevel.level(highPitchPCM)
        #expect(lowLevel >= 0.35 && lowLevel <= 0.90, "expected -32 dBFS speech in 0.35...0.90, got \(lowLevel)")
        #expect(highLevel >= 0.35 && highLevel <= 0.90, "expected -32 dBFS speech in 0.35...0.90, got \(highLevel)")

        // Real frequency-band extraction clearly distinguishes low-pitch vs high-pitch PCM sine waves.
        let lowBands = AudioLevel.spectralBands(lowPitchPCM)
        let highBands = AudioLevel.spectralBands(highPitchPCM)
        #expect(lowBands.count == 12 && highBands.count == 12)

        let lowBandLowPeak = lowBands[0..<4].max() ?? 0
        let lowBandHighPeak = lowBands[8..<12].max() ?? 0
        let highBandLowPeak = highBands[0..<4].max() ?? 0
        let highBandHighPeak = highBands[8..<12].max() ?? 0

        #expect(lowBandLowPeak > 0.45 && lowBandLowPeak > lowBandHighPeak * 4.0,
                "240 Hz tone must concentrate in low bands (\(lowBandLowPeak) vs \(lowBandHighPeak))")
        #expect(highBandHighPeak > 0.45 && highBandHighPeak > highBandLowPeak * 4.0,
                "3500 Hz tone must concentrate in high bands (\(highBandHighPeak) vs \(highBandLowPeak))")
        #expect(lowBands != highBands)
    }

    @Test func micStreamerEmitsBothLevelAndRealSpectralBandsOnEveryBuffer() throws {
        let fmt = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let frames = AVAudioFrameCount(1024)
        let buf = try #require(AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: frames))
        buf.frameLength = frames
        let ch = try #require(buf.floatChannelData?[0])
        for i in 0..<Int(frames) {
            ch[i] = Float(0.08 * sin(2.0 * Double.pi * 240.0 * Double(i) / 48_000.0))
        }

        let mic = MicStreamer()
        var levelCallbacks = 0
        var bandCallbacks = 0
        var lastLevel = 0.0
        var lastBands: [Double] = []
        mic.onLevel = { lv in
            levelCallbacks += 1
            lastLevel = lv
        }
        mic.onBands = { bands in
            bandCallbacks += 1
            lastBands = bands
        }

        mic.handle(buf)
        #expect(levelCallbacks == 1)
        #expect(bandCallbacks == 1)
        #expect(lastLevel >= 0.45)
        #expect(lastBands.count == 12)
        #expect(lastBands[0..<4].max() ?? 0 > 0.30)
        #expect((lastBands[8..<12].max() ?? 1) < (lastBands[0..<4].max() ?? 0))
    }

    @Test func silkRibbonHasZeroFakeUndulationAtSilenceAndDramaticFirstFrameSpeechBloom() {
        // Silence (level == 0): maxOffset < 0.015 and strictly zero frame-to-frame drift across timestamps.
        var maxSilentOffset = 0.0
        for idx in 0..<14 {
            let t0 = LivingSignalMath.silkRibbonPoints(
                ribbonIndex: idx,
                ribbonCount: 14,
                sampleCount: 48,
                bands: Array(repeating: 0, count: 12),
                level: 0,
                time: 0.0,
                active: true,
                reduceMotion: false
            )
            let t1 = LivingSignalMath.silkRibbonPoints(
                ribbonIndex: idx,
                ribbonCount: 14,
                sampleCount: 48,
                bands: Array(repeating: 0, count: 12),
                level: 0,
                time: 2.75,
                active: true,
                reduceMotion: false
            )
            #expect(t0.points == t1.points, "silent ribbon must have strictly zero frame-to-frame drift")
            let peak = t0.points.map { abs($0.offsetY) }.max() ?? 0
            maxSilentOffset = max(maxSilentOffset, peak)
        }
        #expect(maxSilentOffset < 0.015, "silent ribbon maxOffset must be < 0.015, got \(maxSilentOffset)")

        // Smoother phaseTime freezes strictly at 0.0 during silence (zero fake slow oscillation).
        let smoother = LivingSignalSmoother()
        _ = smoother.sample(level: 0, bands: Array(repeating: 0, count: 12), active: true, now: 10.0, initialTime: 0.0)
        var silentSnap = smoother.sample(level: 0, bands: Array(repeating: 0, count: 12), active: true, now: 10.0)
        for frame in 1...60 {
            silentSnap = smoother.sample(
                level: 0,
                bands: Array(repeating: 0, count: 12),
                active: true,
                now: 10.0 + Double(frame) / 60.0
            )
        }
        #expect(silentSnap.phaseTime == 0.0, "silent phaseTime must not drift at all, got \(silentSnap.phaseTime)")

        // Within 1 frame (16 ms) of conversational speech arriving in BuddyModel, displacement blooms > 0.35!
        let model = BuddyModel()
        let speechPCM = Self.pcmSine(hz: 340, dBFS: -24.0)
        model.setMicLevel(AudioLevel.level(speechPCM))
        model.setMicBands(AudioLevel.spectralBands(speechPCM))
        model.advance(pointer: .zero, now: 100.0)
        model.advance(pointer: .zero, now: 100.016) // 1 frame (16 ms)

        let oneFrameLevel = model.audioMeter.level
        let oneFrameBands = model.audioMeter.bands
        #expect(oneFrameLevel > 0.30, "BuddyModel 16 ms attack must lift immediately, got \(oneFrameLevel)")

        let speechPeak = (0..<14).map { idx in
            LivingSignalMath.silkRibbonPoints(
                ribbonIndex: idx,
                ribbonCount: 14,
                sampleCount: 48,
                bands: oneFrameBands,
                level: oneFrameLevel,
                time: 0.25,
                active: true,
                reduceMotion: false
            ).points.map { abs($0.offsetY) }.max() ?? 0
        }.max() ?? 0
        #expect(speechPeak > 0.35, "1-frame (16 ms) speech displacement must exceed 0.35, got \(speechPeak)")

        // Different frequency bands genuinely shape the wave silhouette.
        let lowBands = [0.9, 0.85, 0.75, 0.5, 0.1, 0.05, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0]
        let highBands = [0.0, 0.0, 0.0, 0.0, 0.0, 0.05, 0.1, 0.5, 0.75, 0.85, 0.9, 0.9]
        let lowRibbon = LivingSignalMath.silkRibbonPoints(
            ribbonIndex: 7,
            ribbonCount: 14,
            sampleCount: 48,
            bands: lowBands,
            level: 0.7,
            time: 0.6,
            active: true
        )
        let highRibbon = LivingSignalMath.silkRibbonPoints(
            ribbonIndex: 7,
            ribbonCount: 14,
            sampleCount: 48,
            bands: highBands,
            level: 0.7,
            time: 0.6,
            active: true
        )
        #expect(lowRibbon.points != highRibbon.points)
    }

    @Test func buddyModelAudioMeterPublishesOnlyOnChangeAndStaysQuietInSilence() {
        let model = BuddyModel()
        var publishCount = 0
        let cancellable = model.audioMeter.objectWillChange.sink { _ in
            publishCount += 1
        }
        var whole = 0
        let overlay = model.objectWillChange.sink { whole += 1 }
        defer {
            cancellable.cancel()
            overlay.cancel()
        }

        // 60 silent frames publish ZERO updates (0% UI churn while silent).
        for step in 1...60 {
            model.advance(pointer: .zero, now: 50.0 + Double(step) / 60.0)
        }
        #expect(publishCount == 0, "silent frames must emit zero AudioSignalMeter updates, got \(publishCount)")

        // Live speech publishes immediately and updates both level and bands.
        model.setMicLevel(0.75)
        model.setMicBands([0.8, 0.7, 0.6, 0.4, 0.2, 0.1, 0.05, 0.0, 0.0, 0.0, 0.0, 0.0])
        model.advance(pointer: .zero, now: 52.0 + 1.0 / 60.0)
        #expect(publishCount > 0)
        #expect(model.audioMeter.level > 0.30)
        #expect(model.audioMeter.bands[0] > 0.30)
        #expect(whole == 0, "only the wave is drawn again when you speak, not everything on the screen")
    }
}
