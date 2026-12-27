// ScreenLookMacChrome/HeldSounds.swift
//
// Sounds somebody holds on to: each has an id, plays from anywhere in its file, at any speed, once or round and round,
// and is let go at any time without a click. They go through the shared player's own output and limiter.
// Files are read while they play, so a long song costs no memory.

#if os(macOS)
import AVFoundation
import Foundation

@MainActor
public final class HeldSounds {
    /// More than this and one makes room: the quietest, and of those the oldest.
    public static let most = 24
    /// How a sound goes away: a step every 5 ms, so there is no click and it is silent well within 30 ms.
    static let fade: [Float] = [0.7, 0.4, 0.15, 0]
    static let step = 0.005

    /// How loud all of them are, on top of each one's own. The app sets it from its level for sound effects; 0 is its mute.
    public var level: Double = 1 {
        didSet { if level != oldValue { for sound in playing.values { sound.node.volume = volume(sound) } } }
    }

    /// Which ones play now.
    public var ids: Set<Int> { Set(playing.keys) }

    private final class Sound: @unchecked Sendable {
        let node = AVAudioPlayerNode()
        let speed = AVAudioUnitVarispeed()
        let file: AVAudioFile
        let from: AVAudioFramePosition
        var loud: Double
        let loops: Bool
        /// Where it is done or goes round, and where a round starts again.
        let end, back: AVAudioFramePosition
        let nth: Int
        var began = ProcessInfo.processInfo.systemUptime
        var pausedAt: TimeInterval?

        init(file: AVAudioFile, from: AVAudioFramePosition, loud: Double, speed: Double, loops: Bool, end: AVAudioFramePosition, back: AVAudioFramePosition, nth: Int) {
            (self.file, self.from, self.loud, self.loops, self.end, self.back, self.nth) = (file, from, loud, loops, end, back, nth)
            self.speed.rate = Float(min(4, max(0.25, speed)))
        }

        /// Where in the file it is by now.
        var at: AVAudioFramePosition {
            let gone = ((pausedAt ?? ProcessInfo.processInfo.systemUptime) - began) * Double(speed.rate) * file.processingFormat.sampleRate
            let place = from + AVAudioFramePosition(gone)
            return loops && place >= end ? back + (place - end) % (end - back) : place
        }
    }

    private let engine: AVAudioEngine
    /// Gets the output ready. False: nothing can be heard now.
    private let ready: () -> Bool
    /// Waits, away from the main thread: a busy app must not hold up a stop.
    private let wait: (Double, @escaping @Sendable () -> Void) -> Void
    private var playing: [Int: Sound] = [:]
    private var made = 0

    nonisolated private static let quietly = DispatchQueue(label: "screen-look.held-sounds", qos: .userInteractive)

    init(
        engine: AVAudioEngine, ready: @escaping () -> Bool,
        wait: @escaping (Double, @escaping @Sendable () -> Void) -> Void = { seconds, then in
            quietly.asyncAfter(deadline: .now() + seconds, execute: then)
        }
    ) {
        (self.engine, self.ready, self.wait) = (engine, ready, wait)
    }

    /// How long from now until what is started now is heard, in ms. Somebody who shows a picture along with it waits so long.
    public var latency: Double { engine.outputNode.presentationLatency * 1000 }

    /// Plays a file until it ends or is let go. The same id again starts anew. False when it can't be read or heard.
    /// `from`, `to`, `back`: places in the file, in ms: where it begins, where it ends (nil: with the file), and where each
    /// round after the first begins. `round`: how long one round is, in ms. A packed song may end in silence that isn't part
    /// of it. Without it, a round goes to the end.
    @discardableResult
    public func hold(
        _ id: Int, file url: URL, from ms: Double = 0, to: Double? = nil, back: Double = 0, loud: Double = 1, speed: Double = 1,
        loops: Bool = false, round: Double? = nil
    ) -> Bool {
        letGo(id)
        guard let file = try? AVAudioFile(forReading: url), file.length > 0, ready() else { return false }
        if playing.count >= Self.most, let first = playing.min(by: { ($0.value.loud, $0.value.nth) < ($1.value.loud, $1.value.nth) }) {
            letGo(first.key)
        }
        let rate = file.processingFormat.sampleRate
        func frame(_ ms: Double) -> AVAudioFramePosition { AVAudioFramePosition(min(Double(file.length), (max(0, ms) / 1000 * rate).rounded())) }
        let (from, back) = (frame(ms), frame(back))
        var end = to.map(frame) ?? file.length
        // Under 50 ms is no round: it would only keep the Mac busy.
        if loops, let round, round >= 50 { end = min(end, back + frame(round)) }
        guard from < end, !loops || back < end else { return false }
        made += 1
        start(Sound(file: file, from: from, loud: min(1, max(0, loud)), speed: speed, loops: loops, end: end, back: back, nth: made), as: id)
        return true
    }

    /// Updates the loudness of a playing sound without restarting it.
    public func setLoud(_ id: Int, loud: Double) {
        guard let sound = playing[id] else { return }
        sound.loud = min(1, max(0, loud))
        sound.node.volume = volume(sound)
    }

    /// A call must not advance a held song, even if the output device changes.
    public func pause(_ id: Int, _ paused: Bool) {
        guard let sound = playing[id], paused != (sound.pausedAt != nil) else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if let at = sound.pausedAt {
            sound.began += now - at
            sound.pausedAt = nil
            sound.node.play()
        } else {
            sound.node.pause()
            sound.pausedAt = now
        }
    }

    /// Lets one go: silent within 30 ms.
    public func letGo(_ id: Int) {
        if let sound = playing.removeValue(forKey: id) { fadeOut(sound) }
    }

    /// Lets everything go.
    public func letGo() {
        let all = playing.values
        playing = [:]
        all.forEach(fadeOut)
    }

    /// The output changed, so nothing is connected any more: each goes on where it would be by now.
    func reconnect() {
        let before = playing
        playing = [:]
        for (id, old) in before {
            old.node.stop()
            forget(old)
            guard old.at < old.end, let file = try? AVAudioFile(forReading: old.file.url), ready() else { continue }
            let next = Sound(file: file, from: old.at, loud: old.loud, speed: Double(old.speed.rate), loops: old.loops, end: old.end, back: old.back, nth: old.nth)
            if old.pausedAt != nil { next.pausedAt = next.began }
            start(next, as: id)
        }
    }

    // MARK: -

    private func volume(_ sound: Sound) -> Float { Float(sound.loud * min(1, max(0, level))) }

    private func start(_ sound: Sound, as id: Int) {
        let format = sound.file.processingFormat
        engine.attach(sound.node)
        engine.attach(sound.speed)
        engine.connect(sound.node, to: sound.speed, format: format)
        engine.connect(sound.speed, to: engine.mainMixerNode, format: format)
        sound.node.volume = volume(sound)
        playing[id] = sound
        schedule(sound, from: sound.from, as: id)
        // One round is always waiting behind the one that plays, so there is no gap.
        if sound.loops { schedule(sound, from: sound.back, as: id) }
        if sound.pausedAt == nil { sound.node.play() }
    }

    private func schedule(_ sound: Sound, from: AVAudioFramePosition, as id: Int) {
        let frames = AVAudioFrameCount(sound.end - from)
        sound.node.scheduleSegment(
            sound.file, startingFrame: from, frameCount: frames, at: nil,
            completionCallbackType: sound.loops ? .dataConsumed : SoundPlayer.tellsWhen
        ) { [weak self, weak sound] _ in
            Task { @MainActor [weak self, weak sound] in
                // One that was let go, or started anew, is somebody else by now.
                guard let self, let sound, self.playing[id] === sound else { return }
                if sound.loops {
                    self.schedule(sound, from: sound.back, as: id)
                } else {
                    self.playing[id] = nil
                    self.forget(sound)
                }
            }
        }
    }

    private func fadeOut(_ sound: Sound) {
        let loud = sound.node.volume
        for (nth, share) in Self.fade.enumerated() {
            wait(Double(nth) * Self.step) { sound.node.volume = loud * share }
        }
        wait(Double(Self.fade.count + 1) * Self.step) { [weak self] in
            sound.node.stop()
            Task { @MainActor [weak self] in self?.forget(sound) }
        }
    }

    private func forget(_ sound: Sound) {
        for node in [sound.node, sound.speed] as [AVAudioNode] where node.engine === engine { engine.detach(node) }
    }
}
#endif
