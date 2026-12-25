import AVFoundation
import QuartzCore

/// The music of the first minute (`Resources/show-*.m4a`): the film's score, the chord that waits for the person and the one their
/// click brings, what lies under the steps, their bells, and the end. It has its own player, so a call or a voice is never touched.
/// Without a loudspeaker everything is silent.
@MainActor final class ShowSound {
    enum Piece: String, CaseIterable { case score, waits, comes, under, bells, ready }
    /// The small sounds, one after another in `show-bells`, `space` seconds apart. The first eight are a scale.
    enum Bell: Int { case first = 0, last = 7, out, flies, lamp, key }
    static let space = 4.0

    private let engine = AVAudioEngine()
    private var players: [Piece: AVAudioPlayerNode] = [:]
    private var files: [Piece: AVAudioFile] = [:]
    /// How loud each piece is, where that goes, and how fast.
    private var levels: [Piece: (now: Float, to: Float, aSecond: Float)] = [:]
    private(set) var isRunning = false
    /// Four bells can ring at once.
    private var ringers: [AVAudioPlayerNode] = []
    private var rings = 0

    var isOn: Bool { didSet { engine.mainMixerNode.outputVolume = isOn ? 1 : 0 } }

    init(isOn: Bool = true, find: (Piece) -> URL?) {
        self.isOn = isOn
        for piece in Piece.allCases {
            guard let url = find(piece), let file = try? AVAudioFile(forReading: url) else { continue }
            let player = AVAudioPlayerNode()
            engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode, format: file.processingFormat)
            (players[piece], files[piece]) = (player, file)
        }
        if let bells = files[.bells] {
            ringers = (0..<4).map { _ in AVAudioPlayerNode() }
            for ringer in ringers {
                engine.attach(ringer)
                engine.connect(ringer, to: engine.mainMixerNode, format: bells.processingFormat)
            }
        }
        engine.mainMixerNode.outputVolume = isOn ? 1 : 0
        engine.prepare()
    }

    /// Seconds from a sound being played to being heard. Loudspeakers without a wire need some, and the picture waits for them.
    var late: Double { isRunning ? min(max(engine.outputNode.presentationLatency, 0), 0.6) : 0 }

    private func run() -> Bool {
        if !engine.isRunning {
            do { try engine.start() } catch { NSLog("show: no sound: %@", error.localizedDescription) }
        }
        isRunning = engine.isRunning
        return isRunning
    }

    /// Nothing is heard yet. The first start takes a moment, and nobody should see that.
    func wake() { _ = run() }

    /// Plays a piece at a moment of the clock pictures go by (`CACurrentMediaTime`).
    func play(_ piece: Piece, at host: Double, again: Bool = false, level: Float = 1) {
        guard let player = players[piece], let file = files[piece], run() else { return }
        player.stop()
        levels[piece] = (level, level, 0)
        player.volume = level
        let when = AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: max(host, CACurrentMediaTime())))
        if again {
            guard let whole = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)) else { return }
            file.framePosition = 0
            guard (try? file.read(into: whole)) != nil else { return }
            player.scheduleBuffer(whole, at: nil, options: .loops)
        } else {
            player.scheduleFile(file, at: nil)
        }
        player.play(at: when)
    }

    /// Rings a bell: a step of the scale, or one of the others.
    func ring(_ bell: Int, after seconds: Double = 0) {
        guard let file = files[.bells], !ringers.isEmpty, run() else { return }
        let ringer = ringers[rings % ringers.count], rate = file.processingFormat.sampleRate
        rings += 1
        ringer.stop()
        ringer.scheduleSegment(file, startingFrame: AVAudioFramePosition(Double(bell) * Self.space * rate), frameCount: AVAudioFrameCount((Self.space - 0.05) * rate), at: nil)
        ringer.play(at: AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: CACurrentMediaTime() + seconds)))
    }

    func ring(_ bell: Bell) { ring(bell.rawValue) }

    /// A piece gets louder or softer over some seconds. At nothing it ends.
    func bring(_ piece: Piece, to level: Float, over seconds: Double) {
        guard let from = levels[piece]?.now else { return }
        levels[piece] = (from, level, abs(level - from) / Float(max(seconds, 0.01)))
    }

    /// Once a frame.
    func go(by seconds: Double) {
        for (piece, one) in levels where one.now != one.to {
            let step = one.aSecond * Float(seconds), next = one.to > one.now ? min(one.now + step, one.to) : max(one.now - step, one.to)
            levels[piece]?.now = next
            players[piece]?.volume = next
            if next == 0 { players[piece]?.stop() }
        }
    }

    func end() {
        (Array(players.values) + ringers).forEach { $0.stop() }
        engine.stop()
        isRunning = false
    }
}
