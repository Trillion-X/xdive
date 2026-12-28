import AVFoundation
import Testing
@testable import xdive_voice

/// What the player would send to the speakers, as numbers. Nothing sounds: `swift test` in this folder.
struct PlayerTests {
    private static let format = AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1)!
    /// Two seconds that reach the edge once they are made louder, as the loud syllables of a voice do.
    private static let tone = (0..<48_000).map { 0.5 * sin(2 * Float.pi * 300 * Float($0) / 24_000) }

    /// Half a second into a line.
    private func speaking(at volume: Float, whileListening: Bool, with one: Player? = nil) throws -> Player {
        let player = one ?? Player(muted: false)
        if one == nil { try player.engine.enableManualRenderingMode(.offline, format: Self.format, maximumFrameCount: 240) }
        player.begin(volume: volume, whileListening: whileListening)
        try player.add(Self.tone)
        for _ in 0..<50 { _ = try next(player) }
        return player
    }

    /// How loud the next 10 ms are.
    private func next(_ player: Player) throws -> Float {
        let sound = AVAudioPCMBuffer(pcmFormat: Self.format, frameCapacity: 240)!
        #expect(try player.engine.renderOffline(240, to: sound) == .success)
        return UnsafeBufferPointer(start: sound.floatChannelData![0], count: Int(sound.frameLength)).map(abs).max() ?? 0
    }

    @Test(arguments: [false, true]) func halfTheVolumeIsHalfAsLoud(whileListening: Bool) throws {
        let whole = try next(speaking(at: 1, whileListening: whileListening))
        #expect(whole > 0.6, "the limiter is at work")
        for volume: Float in [0.5, 0.3] {
            let part = try next(speaking(at: volume, whileListening: whileListening)) / whole
            #expect(abs(part - volume) < 0.03, "at \(volume) it is \(part) as loud")
        }
    }

    @Test func aStoppedVoiceFadesAwayAndTheNextLineIsAsLoudAsBefore() throws {
        let player = try speaking(at: 1, whileListening: true), whole = try next(player), over = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            player.stop(fade: 0.3)
            over.signal()
        }
        var heard: [Float] = []
        while over.wait(timeout: .now() + .milliseconds(4)) == .timedOut { heard.append(try next(player) / whole) }
        let share = heard.reduce(0, +) / Float(heard.count)
        #expect(share < 0.55, "evenly down to nothing is 0.45, staying loud and then breaking off is 0.64, and it was \(share)")
        #expect(abs(try next(speaking(at: 1, whileListening: true, with: player)) / whole - 1) < 0.03)
    }
}
