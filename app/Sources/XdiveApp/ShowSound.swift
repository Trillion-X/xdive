import AVFoundation
import QuartzCore

/// The music of the first minute (`Resources/show-*.m4a`): the film's score, the chord that waits for the person and the one their
/// click brings, what lies under the steps, their bells, and the end. It has its own player, so a call or a voice is never touched.
/// Without a loudspeaker everything is silent.
@MainActor final class ShowSound {
    enum Piece: String, CaseIterable { case score, waits, comes, under, bells, ready }
    /// The small sounds, one after another in `show-bells`, `space` seconds apart. The first eight are a scale.
    enum Bell: Int { case first = 0, last = 7, out, flies, lamp, key }
    /// The three CC0 marimba click notes from `living-cursors/click-*.mp3` (G, B, and three-octave C on the person's click).
    enum ClickNote: String, CaseIterable { case first = "click-1", second = "click-2", last = "click-last" }
    static let space = 4.0

    private let engine = AVAudioEngine()
    private var players: [Piece: AVAudioPlayerNode] = [:]
    private var files: [Piece: AVAudioFile] = [:]
    private var clickPlayers: [ClickNote: AVAudioPlayerNode] = [:]
    private var clickFiles: [ClickNote: AVAudioFile] = [:]
    /// How loud each piece is, where that goes, and how fast.
    private var levels: [Piece: (now: Float, to: Float, aSecond: Float)] = [:]
    private(set) var isRunning = false
    /// Since when each piece plays, and whether it goes round.
    private var began: [Piece: (at: Double, again: Bool)] = [:]
    private var moves: (any NSObjectProtocol)?
    /// Four bells can ring at once.
    private var ringers: [AVAudioPlayerNode] = []
    private var rings = 0
    /// Until when something is heard: a bell rings out, and what fades is gone by then.
    private(set) var heardUntil = 0.0
    /// It is told to rest, and what ends it when nothing is heard any more.
    private var rests = false, resting: Task<Void, Never>?
    var isResting: Bool { resting != nil }
    var hasLoadedAudio: Bool { !files.isEmpty || !clickFiles.isEmpty }

    var isOn: Bool { didSet { engine.mainMixerNode.outputVolume = isOn ? 1 : 0 } }

    init(
        isOn: Bool = true,
        findClick: ((ClickNote) -> URL?)? = nil,
        find: (Piece) -> URL?
    ) {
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
        if let findClick {
            for note in ClickNote.allCases {
                if let url = findClick(note),
                   let file = try? AVAudioFile(forReading: url) {
                    let player = AVAudioPlayerNode()
                    engine.attach(player)
                    engine.connect(player, to: engine.mainMixerNode, format: file.processingFormat)
                    (clickPlayers[note], clickFiles[note]) = (player, file)
                }
            }
        }
        guard !files.isEmpty || !clickFiles.isEmpty else { return }
        engine.mainMixerNode.outputVolume = isOn ? 1 : 0
        engine.prepare()
    }

    /// The sound moved, for example into your AirPods. macOS stops everything then, so each piece goes on where it would be by now.
    private func goesOn() {
        guard isRunning else { return }
        for (piece, one) in began { if let level = levels[piece], level.now > 0 || level.to > 0 { play(piece, at: one.at, again: one.again, level: level.now, to: level.to, aSecond: level.aSecond) } }
    }

    /// Seconds from a sound being played to being heard. Loudspeakers without a wire need some, and the picture waits for them.
    var late: Double { isRunning ? min(max(engine.outputNode.presentationLatency, 0), 0.6) : 0 }

    private func run() -> Bool {
        if !engine.isRunning {
            do { try engine.start() } catch { NSLog("show: no sound: %@", error.localizedDescription) }
        }
        isRunning = engine.isRunning
        if moves == nil {
            moves = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.goesOn() }
            }
        }
        return isRunning
    }

    /// Nothing is heard yet. The first start takes a moment, and nobody should see that.
    func wake() { _ = run() }

    /// Plays a piece from a moment of the clock pictures go by (`CACurrentMediaTime`). If that is past, it comes in where it would be now.
    func play(_ piece: Piece, at host: Double, again: Bool = false, level: Float = 1) { play(piece, at: host, again: again, level: level, to: level, aSecond: 0) }

    private func play(_ piece: Piece, at host: Double, again: Bool, level: Float, to: Float, aSecond: Float) {
        guard let player = players[piece], let file = files[piece], run() else { return }
        player.stop()
        (levels[piece], began[piece]) = ((level, to, aSecond), (host, again))
        player.volume = level
        let now = CACurrentMediaTime(), when = AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: max(host, now)))
        if again {
            guard let whole = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)) else { return }
            file.framePosition = 0
            guard (try? file.read(into: whole)) != nil else { return }
            player.scheduleBuffer(whole, at: nil, options: .loops)
        } else {
            let gone = AVAudioFramePosition(max(now - host, 0) * file.processingFormat.sampleRate)
            guard gone < file.length else { return }
            player.scheduleSegment(file, startingFrame: gone, frameCount: AVAudioFrameCount(file.length - gone), at: nil)
        }
        player.play(at: when)
    }

    /// Rings a bell: a step of the scale, or one of the others.
    func ring(_ bell: Int, after seconds: Double = 0, level: Float = 1) {
        isHeard(until: CACurrentMediaTime() + seconds + Self.space)
        guard let file = files[.bells], !ringers.isEmpty, run() else { return }
        let ringer = ringers[rings % ringers.count], rate = file.processingFormat.sampleRate
        rings += 1
        ringer.stop()
        ringer.volume = level
        ringer.scheduleSegment(file, startingFrame: AVAudioFramePosition(Double(bell) * Self.space * rate), frameCount: AVAudioFrameCount((Self.space - 0.05) * rate), at: nil)
        ringer.play(at: AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: CACurrentMediaTime() + seconds)))
    }

    func ring(_ bell: Bell) { ring(bell.rawValue) }

    /// Plays one of the three CC0 marimba living-cursor click notes (`click-1`, `click-2`, `click-last`).
    func click(_ note: ClickNote, after seconds: Double = 0, level: Float = 0.85) {
        isHeard(until: CACurrentMediaTime() + seconds + 1.8)
        guard let player = clickPlayers[note], let file = clickFiles[note], run() else { return }
        player.stop()
        player.volume = level
        player.scheduleFile(file, at: nil)
        player.play(at: AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: CACurrentMediaTime() + seconds)))
    }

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

    /// All that plays fades over some seconds, and from now on the loudspeaker is left alone whenever nothing is heard any more: the last
    /// bell rings out first, and one that comes later wakes it only for itself.
    func rest(over seconds: Double) {
        Piece.allCases.forEach { bring($0, to: 0, over: seconds) }
        rests = true
        isHeard(until: CACurrentMediaTime() + seconds)
    }

    private func isHeard(until then: Double) {
        heardUntil = max(heardUntil, then)
        guard rests, resting == nil else { return }
        resting = Task {
            var last = CACurrentMediaTime()
            while last < heardUntil {
                try? await Task.sleep(for: .seconds(0.1))
                let now = CACurrentMediaTime()
                go(by: now - last)
                last = now
            }
            end()
            resting = nil
        }
    }

    private func end() {
        (Array(players.values) + Array(clickPlayers.values) + ringers).forEach { $0.stop() }
        engine.stop()
        isRunning = false
        moves.map(NotificationCenter.default.removeObserver)
        moves = nil
    }
}
