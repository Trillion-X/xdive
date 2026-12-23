import AVFoundation
import ScreenLookMacChrome
import Testing
@testable import XdiveClient

/// The hover card's message box draws the same wave as the menu, so quiet speech must reach the
/// same height there. It used a linear scale and the first channel only, and the wave lay flat.
@Test(arguments: [false, true]) func quietSpeechOnAnyChannelMovesTheWaveLikeTheMainMicrophone(interleaved: Bool) throws {
    let layout = try #require(AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | 3))
    let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, interleaved: interleaved, channelLayout: layout)
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1024))
    buffer.frameLength = 1024
    let data = try #require(buffer.floatChannelData)
    for channel in 0..<3 {
        let samples = interleaved ? data[0] + channel : data[channel]
        for i in 0..<1024 {
            samples[i * buffer.stride] = channel == 2 ? Float(0.005 * 2.0.squareRoot() * sin(Double(i) * 0.12)) : 0
        }
    }
    let heard = try #require(DictationLevel.measure(buffer))
    #expect(abs(heard.level - AudioLevel.perceptualLevel(rms: 0.005)) < 0.03)
    #expect(heard.level > 0.3)
    #expect(heard.bands.count == AudioSignalMeter.bandCount)
    #expect(heard.bands.allSatisfy { $0 > 0.2 })

    for channel in 0..<3 {
        let samples = interleaved ? data[0] + channel : data[channel]
        for i in 0..<1024 { samples[i * buffer.stride] = 0 }
    }
    let silent = try #require(DictationLevel.measure(buffer))
    #expect(silent.level == 0)
    #expect(silent.bands.allSatisfy { $0 == 0 })
}
