import AVFoundation
import Testing
@testable import XdiveClient

/// One microphone, heard by the app and by dictation in an agent's card. No real microphone opens here.
struct SharedMicrophoneTests {
    private func sound(_ amplitude: Float = 0.2) -> AVAudioPCMBuffer {
        let format = AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 2_400)!
        buffer.frameLength = 2_400
        for i in 0..<2_400 { buffer.floatChannelData![0][i] = amplitude * sin(Float(i) * 0.1) }
        return buffer
    }

    @Test func aBufferForDictationKeepsTheWaveAndItsLoudness() throws {
        let samples: [Int16] = [0, 16_384, -16_384, 32_767]
        let buffer = try #require(PCMConverter.floatBuffer(samples))
        #expect(buffer.frameLength == 4 && buffer.format.sampleRate == 24_000)
        #expect((0..<4).map { buffer.floatChannelData![0][$0] } == [0, 0.5, -0.5, Float(32_767) / 32_768])
    }

    @Test func withNobodyElseTheAppHearsAsBefore() {
        let mic = MicStreamer()
        var levels = 0
        mic.onLevel = { _ in levels += 1 }
        mic.handle(sound())
        #expect(levels == 1)
    }
}
