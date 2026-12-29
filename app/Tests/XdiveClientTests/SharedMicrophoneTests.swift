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

    /// Off and on again while it still opens: the first start fails late, and the second one is what counts.
    @Test func aStartThatFailsLateTakesNothingFromTheNextOne() async {
        let mic = MicStreamer(), late = DispatchSemaphore(value: 0), (says, say) = AsyncStream<String>.makeStream()
        mic.voiceProcessingPolicy = .plain
        var tries = 0, levels = 0, next = says.makeAsyncIterator()
        mic.opens = { _, _ in
            tries += 1
            guard tries == 1 else { return }
            say.yield("it opens")
            late.wait()
            throw CocoaError(.featureUnsupported)
        }
        mic.onLevel = { _ in levels += 1 }
        mic.startAsync { say.yield("first, \($0 == nil ? "nothing wrong" : "failed")") }
        #expect(await next.next() == "it opens")
        mic.startAsync { say.yield("second, \($0 == nil ? "nothing wrong" : "failed")") }
        late.signal()
        #expect(await next.next() == "first, nothing wrong", "nobody waits for that one any more")
        #expect(await next.next() == "second, nothing wrong")
        let done = mic.listen({ _ in }, failed: { _ in })  // dictation in a card hears it too
        mic.handle(sound())
        #expect(levels == 1 && tries == 2, "the app still hears")
        done()
    }

    /// macOS changes its sound setup in the middle of a start and refuses it: the person presses once all the same.
    @Test func aRefusedStartIsTriedAgainBeforeAnybodyHearsOfIt() async {
        for refusals in [1, 2, 3] {
            let mic = MicStreamer(), (says, say) = AsyncStream<String>.makeStream()
            mic.voiceProcessingPolicy = .plain
            var tries = 0, next = says.makeAsyncIterator()
            mic.opens = { _, _ in
                tries += 1
                if tries <= refusals { throw CocoaError(.featureUnsupported) }
            }
            mic.startAsync { say.yield($0 == nil ? "open" : "failed") }
            #expect(await next.next() == (refusals < 3 ? "open" : "failed"))
            #expect(tries == min(refusals + 1, 3))
        }
    }

    /// Closed again while it waits for its next try: it stays closed.
    @Test func aStopWhileItWaitsForTheNextTryCounts() async {
        let mic = MicStreamer(), (says, say) = AsyncStream<String>.makeStream()
        mic.voiceProcessingPolicy = .plain
        var tries = 0, next = says.makeAsyncIterator()
        mic.opens = { _, _ in
            tries += 1
            say.yield("refused")
            throw CocoaError(.featureUnsupported)
        }
        mic.startAsync { say.yield($0 == nil ? "nothing wrong" : "failed") }
        #expect(await next.next() == "refused")
        mic.stopAsync()
        #expect(await next.next() == "nothing wrong")
        #expect(tries == 1)
    }

    @Test func withNobodyElseTheAppHearsAsBefore() {
        let mic = MicStreamer()
        var levels = 0
        mic.onLevel = { _ in levels += 1 }
        mic.handle(sound())
        #expect(levels == 1)
    }
}
