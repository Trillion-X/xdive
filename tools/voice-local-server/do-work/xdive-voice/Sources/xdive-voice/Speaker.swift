import AVFoundation
import FluidAudio
import Foundation

/// Speaks lines one after another, in the order asked. A stop ends the line playing and drops the ones waiting.
actor Speaker {
    private let kokoro: KokoroAneManager
    private let player: Player
    private var last: Task<Void, Never>?
    private var stops = 0
    private var making = 0
    private var rest: Task<Void, Never>?
    /// The loaded voice takes 400 MB, so it is let go when nobody has asked for a while. Loading it again takes a second.
    private let restAfter = Double(ProcessInfo.processInfo.environment["XDIVE_VOICE_REST_SECONDS"] ?? "") ?? 300

    init(kokoro: KokoroAneManager, muted: Bool) {
        self.kokoro = kokoro
        player = Player(muted: muted)
    }

    func wav(_ text: String, voice: String, speed: Float) async throws -> Data {
        try await awake { try await kokoro.synthesize(text: text, voice: voice, speed: speed) }
    }

    private func awake<T>(_ work: () async throws -> T) async throws -> T {
        rest?.cancel()
        making += 1
        defer {
            making -= 1
            rest = Task {
                try? await Task.sleep(for: .seconds(restAfter))
                if !Task.isCancelled, making == 0 { await kokoro.cleanup() }
            }
        }
        try await kokoro.initialize()
        return try await work()
    }

    /// Returns when the line has been heard: true, or false when it was stopped.
    func say(_ text: String, voice: String, speed: Float, volume: Float, whileListening: Bool) async throws -> Bool {
        let before = last
        let asked = stops
        let line = Task {
            await before?.value
            return try await awake { try await play(text, voice: voice, speed: speed, volume: volume, whileListening: whileListening, asked: asked) }
        }
        last = Task { _ = try? await line.value }
        return try await line.value
    }

    private func play(_ text: String, voice: String, speed: Float, volume: Float, whileListening: Bool, asked: Int) async throws -> Bool {
        guard asked == stops else { return false }
        player.begin(volume: volume, whileListening: whileListening)
        // Each part plays while the next one is made.
        for try await part in kokoro.synthesizeStreaming(text: text, voice: voice, speed: speed) {
            guard asked == stops else { return false }
            try player.add(part.samples)
        }
        await player.finish()
        return asked == stops
    }

    func stop(fade: Double) {
        stops += 1
        player.stop(fade: fade)
    }

    nonisolated func setVolume(_ volume: Float) { player.setVolume(volume) }
}

/// Plays 24 kHz sound in short slices. Counting the slices heard lets a line go on from the same word when the
/// speakers change (headphones in, AirPods off), which stops the engine.
final class Player: @unchecked Sendable {
    private static let rate = 24_000.0
    private static let slice = 2_400
    private let queue = DispatchQueue(label: "ai.xdive.voice.player")
    private let format = AVAudioFormat(standardFormatWithSampleRate: Player.rate, channels: 1)!
    let engine = AVAudioEngine()
    private let node = AVAudioPlayerNode()
    /// A voice is made at around -20 LUFS and a video at around -14, so at the same volume of the Mac a voice was a whisper beside it. Every line
    /// goes out through this: louder, and never over the edge.
    private let louder = AVAudioUnitEffect(audioComponentDescription: AudioComponentDescription(
        componentType: kAudioUnitType_Effect, componentSubType: kAudioUnitSubType_PeakLimiter,
        componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0))
    private static let louderBy: Float = 9
    /// What macOS takes from every other program while one of them hears a person through Apple's echo filter.
    private static let turnedDownBy: Float = 4
    private let muted: Bool

    private var slices: [ArraySlice<Float>] = []
    private var heard = 0
    /// Goes up whenever scheduled sound is dropped, so its late callbacks count for nothing.
    private var round = 0
    private var waiting: CheckedContinuation<Void, Never>?
    /// When the last scheduled slice ends, muted.
    private var mutedEnd = DispatchTime.now()

    init(muted: Bool) {
        self.muted = muted
        engine.attach(node)
        engine.attach(louder)
        NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) {
            [weak self] _ in self?.queue.async { self?.goOnAfterChange() }
        }
    }

    func begin(volume: Float, whileListening: Bool) {
        queue.sync {
            drop()
            node.volume = volume  // macOS applies it in the mixer, so after the limiter: half of it is half as loud
            let gain = Self.louderBy + (whileListening ? Self.turnedDownBy : 0)
            AudioUnitSetParameter(louder.audioUnit, kLimiterParam_PreGain, kAudioUnitScope_Global, 0, gain, 0)
        }
    }

    func add(_ samples: [Float]) throws {
        try queue.sync {
            let from = slices.count
            slices += stride(from: 0, to: samples.count, by: Self.slice).map {
                samples[$0..<min($0 + Self.slice, samples.count)]
            }
            try start()
            schedule(from: from)
        }
    }

    /// Waits until everything added has been heard, or stopped.
    func finish() async {
        await withCheckedContinuation { done in
            queue.async {
                self.waiting = done
                self.checkDone()
            }
        }
    }

    func stop(fade: Double) {
        queue.sync {
            let volume = node.volume
            for step in stride(from: 9, through: 0, by: -1) where heard < slices.count && !muted {
                node.volume = volume * Float(step) / 10
                Thread.sleep(forTimeInterval: min(max(fade, 0), 0.3) / 10)
            }
            drop()
        }
    }

    func setVolume(_ volume: Float) { queue.async { self.node.volume = volume } }

    private func drop() {
        round += 1
        slices = []
        heard = 0
        mutedEnd = .now()
        if !muted { node.stop() }
        checkDone()
    }

    private func start() throws {
        guard !muted, !engine.isRunning else { return }
        engine.connect(node, to: louder, format: format)
        engine.connect(louder, to: engine.mainMixerNode, format: format)
        engine.mainMixerNode.outputVolume = 0.89
        try engine.start()
    }

    private func schedule(from first: Int) {
        let round = self.round
        for slice in slices[first...] {
            if muted {
                mutedEnd = max(mutedEnd, .now()) + Double(slice.count) / Self.rate
                queue.asyncAfter(deadline: mutedEnd) { self.sliceHeard(round) }
                continue
            }
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(slice.count))!
            buffer.frameLength = buffer.frameCapacity
            slice.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: $0.count) }
            node.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { _ in
                self.queue.async { self.sliceHeard(round) }
            }
        }
        if !muted { node.play() }
    }

    private func sliceHeard(_ round: Int) {
        guard round == self.round else { return }
        heard += 1
        checkDone()
    }

    private func checkDone() {
        guard heard >= slices.count else { return }
        waiting?.resume()
        waiting = nil
        // An idle engine keeps the speakers, and AirPods on another device, busy.
        let round = self.round
        queue.asyncAfter(deadline: .now() + 5) {
            if round == self.round, self.heard >= self.slices.count { self.engine.stop() }
        }
    }

    private func goOnAfterChange() {
        guard heard < slices.count else { return }
        round += 1
        node.stop()
        do {
            try start()
            schedule(from: heard)
        } catch {
            // No speakers at all: the line ends here instead of holding up the next one.
            FileHandle.standardError.write(Data("the speakers went away: \(error)\n".utf8))
            drop()
        }
    }
}
