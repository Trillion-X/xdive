// HeldSoundsTests: held sounds on an engine that renders into memory. Nothing reaches a speaker, and the test turns the clock.

import AVFoundation
import XCTest
@testable import ScreenLookMacChrome

@MainActor final class HeldSoundsTests: XCTestCase {
    private let rate = 48_000.0
    private var engine: AVAudioEngine!
    private var sounds: HeldSounds!
    private var folder: URL!
    /// What waits for its time, in seconds of rendered sound.
    private var waits: [(at: Double, then: @Sendable () -> Void)] = []
    private var now = 0.0

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("held-sounds-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        engine = AVAudioEngine()
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2))
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4_096)
        _ = engine.mainMixerNode
        (waits, now) = ([], 0)
        sounds = HeldSounds(engine: engine, ready: { [engine] in
            guard let engine else { return false }
            return engine.isRunning || (try? engine.start()) != nil
        }, wait: { [unowned self] seconds, then in
            MainActor.assumeIsolated { waits.append((now + seconds, then)) }
        })
    }

    override func tearDown() async throws {
        engine.stop()
        try? FileManager.default.removeItem(at: folder)
    }

    /// A deep tone, so that a jump in it is a click and not the tone itself. It may end in silence, as a packed song can.
    private func tone(_ name: String, seconds: Double, silent: Double = 0) throws -> URL {
        let url = folder.appendingPathComponent(name)
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1))
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        let frames = AVAudioFrameCount((seconds + silent) * rate)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        for frame in 0..<Int(frames) {
            buffer.floatChannelData![0][frame] = Double(frame) < seconds * rate ? Float(0.5 * sin(2 * .pi * 110 * Double(frame) / rate)) : 0
        }
        try file.write(from: buffer)
        return url
    }

    /// Renders this many seconds, 5 ms at a time, and does what falls due on the way.
    private func hear(_ seconds: Double) throws -> [Float] {
        var heard: [Float] = []
        let block = AVAudioFrameCount(rate * 0.005)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: block))
        for _ in 0..<Int((seconds / 0.005).rounded()) {
            let due = waits.filter { $0.at <= now + 1e-9 }
            waits.removeAll { $0.at <= now + 1e-9 }
            due.forEach { $0.then() }
            XCTAssertEqual(try engine.renderOffline(block, to: buffer), .success)
            heard += UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength))
            now += 0.005
        }
        return heard
    }

    /// A file is read in the background, so the first blocks may still be empty.
    private func untilHeard() async throws {
        for _ in 0..<200 {
            if try loudest(hear(0.02)) > 0.05 { return }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTFail("nothing was heard")
    }

    private func loudest(_ heard: [Float]) -> Float { heard.map(abs).max() ?? 0 }
    private func jump(_ heard: [Float]) -> Float { zip(heard, heard.dropFirst()).map { abs($0 - $1) }.max() ?? 0 }

    func testLetGoIsSilentWithin30MsWithoutAClick() async throws {
        XCTAssertTrue(sounds.hold(1, file: try tone("long.wav", seconds: 5), loud: 0.8))
        try await untilHeard()
        let playing = try hear(0.1)
        sounds.letGo(1)
        XCTAssertTrue(sounds.ids.isEmpty)
        let leaving = try hear(0.03)
        let after = try hear(0.05)
        print("MEASURED loud \(loudest(playing)), after 30 ms \(loudest(after)); biggest jump \(jump(playing)) playing, \(jump(Array(playing.suffix(1)) + leaving)) leaving")
        XCTAssertGreaterThan(loudest(playing), 0.2)
        XCTAssertLessThan(loudest(after), 0.0001)
        XCTAssertLessThan(jump(Array(playing.suffix(1)) + leaving), 0.12, "a click")
    }

    func testAllOfThemGoTogether() async throws {
        let file = try tone("long.wav", seconds: 5)
        for id in 1...5 { sounds.hold(id, file: file, loud: 0.3) }
        try await untilHeard()
        sounds.letGo()
        XCTAssertTrue(sounds.ids.isEmpty)
        _ = try hear(0.03)
        XCTAssertLessThan(loudest(try hear(0.05)), 0.0001)
    }

    func testTheLevelAndTheMuteCountAtOnce() async throws {
        sounds.hold(1, file: try tone("long.wav", seconds: 5))
        try await untilHeard()
        let full = loudest(try hear(0.05))
        sounds.level = 0.5
        _ = try hear(0.05)
        XCTAssertEqual(loudest(try hear(0.05)), full / 2, accuracy: full * 0.05)
        sounds.level = 0
        _ = try hear(0.05)
        XCTAssertLessThan(loudest(try hear(0.05)), 0.0001)
        XCTAssertEqual(sounds.ids, [1], "muted, it goes on")
    }

    func testTwentyFourAtMostAndTheOldQuietOneGoesFirst() throws {
        let file = try tone("long.wav", seconds: 5)
        for id in 1...24 { sounds.hold(id, file: file, loud: id == 7 || id == 9 ? 0.1 : 0.5) }
        XCTAssertEqual(sounds.ids.count, HeldSounds.most)
        sounds.hold(25, file: file, loud: 0.5)
        XCTAssertEqual(sounds.ids, Set(1...25).subtracting([7]))
        sounds.hold(26, file: file, loud: 0.5)
        sounds.hold(27, file: file, loud: 0.5)
        XCTAssertEqual(sounds.ids, Set(1...27).subtracting([7, 9, 1]))
        sounds.hold(27, file: file, loud: 0.5)
        XCTAssertEqual(sounds.ids.count, HeldSounds.most, "the same id again is the same place")
    }

    func testOnceEndsAndRoundAndRoundDoesNot() async throws {
        let file = try tone("short.wav", seconds: 0.2)
        sounds.hold(1, file: file, loud: 0.4)
        sounds.hold(2, file: file, loud: 0.4, loops: true)
        for _ in 0..<60 where sounds.ids.count > 1 {
            _ = try hear(0.05)
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertEqual(sounds.ids, [2])
        XCTAssertGreaterThan(loudest(try hear(0.1)), 0.1, "it goes round")
    }

    /// 0.2 s are whole waves of the tone, so a round that begins at the right moment can't be told from the one before.
    func testARoundIsAsLongAsItSaysHoweverTheFileEnds() async throws {
        sounds.hold(1, file: try tone("packed.wav", seconds: 0.2, silent: 0.023), loops: true, round: 200)
        try await untilHeard()
        var heard: [Float] = []
        for _ in 0..<20 {
            heard += try hear(0.05)
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        var (hole, longest) = (0, 0)
        for one in heard { hole = abs(one) < 0.001 ? hole + 1 : 0; longest = max(longest, hole) }
        print("MEASURED longest silence in five rounds: \(Double(longest) / rate * 1000) ms; biggest jump \(jump(heard))")
        XCTAssertLessThan(longest, 48, "a hole at every round")
        XCTAssertLessThan(jump(heard), 0.02, "a click at every round")
    }

    func testARoundThatIsNoneIsTheWholeFile() async throws {
        let file = try tone("short.wav", seconds: 0.2)
        for (id, round) in [0, -5, .nan, .infinity, 1e300, 49].enumerated() {
            XCTAssertTrue(sounds.hold(id, file: file, loud: 0.1, loops: true, round: round), "\(round)")
        }
        XCTAssertFalse(sounds.hold(9, file: file, from: 150, loops: true, round: 100), "it begins after its own end")
        try await untilHeard()
        XCTAssertEqual(sounds.ids.count, 6)
    }

    func testFromTheMiddleAndFaster() throws {
        let file = try tone("long.wav", seconds: 1)
        XCTAssertTrue(sounds.hold(1, file: file, from: 900, speed: 2))
        XCTAssertFalse(sounds.hold(2, file: file, from: 1_500), "there is nothing after its end")
        XCTAssertFalse(sounds.hold(3, file: folder.appendingPathComponent("none.wav")))
        XCTAssertEqual(sounds.ids, [1])
    }

    /// Five seconds, each as loud as its number says, so that what is heard says where in the file it is from.
    private func steps() throws -> URL {
        let url = folder.appendingPathComponent("steps.wav")
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1))
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(5 * rate)))
        buffer.frameLength = AVAudioFrameCount(5 * rate)
        for frame in 0..<Int(5 * rate) { buffer.floatChannelData![0][frame] = Float(frame / Int(rate) + 1) * 0.1 }
        try file.write(from: buffer)
        return url
    }

    /// Which second of the file each 100 ms of what was heard is from, from the first that was heard.
    private func seconds(_ heard: [Float]) -> [Int] {
        let first = heard.firstIndex { $0 > 0.05 } ?? heard.count
        // A sound of one channel comes out of both ears at this much of its level.
        let ear = Float(0.5).squareRoot()
        return stride(from: first + 2_400, to: heard.count, by: 4_800).map { Int((heard[$0] / ear * 10).rounded()) - 1 }
    }

    func testPausedMusicContinuesAtTheSameFrame() throws {
        XCTAssertTrue(sounds.hold(1, file: try steps(), from: 1200, loops: true))
        _ = try hear(0.15)
        sounds.pause(1, true)
        _ = try hear(0.1)
        XCTAssertLessThan(loudest(try hear(1.1)), 0.001)
        sounds.pause(1, false)
        XCTAssertEqual(seconds(try hear(0.3)).first, 1)
    }

    func testAPartOfAFileEndsAndGoesRoundInsideIt() async throws {
        let file = try steps()
        XCTAssertTrue(sounds.hold(1, file: file, from: 1_000, to: 3_000, back: 1_000, loops: true))
        var heard: [Float] = []
        for _ in 0..<100 {
            heard += try hear(0.05)
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        let round = [Int](repeating: 1, count: 10) + [Int](repeating: 2, count: 10)
        XCTAssertEqual(Array(seconds(heard).prefix(45)), Array((round + round + round).prefix(45)), "seconds 1 and 2, again and again")
        sounds.letGo()
        _ = try hear(0.05)

        // A part of a song that goes to its end: the row says how long that is, whatever silence the file ends in.
        XCTAssertTrue(sounds.hold(4, file: file, from: 1_000, back: 1_000, loops: true, round: 2_000))
        var song: [Float] = []
        for _ in 0..<100 {
            song += try hear(0.05)
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        XCTAssertEqual(Array(seconds(song).prefix(45)), Array((round + round + round).prefix(45)), "the same, said by its length")
        sounds.letGo()
        _ = try hear(0.05)

        XCTAssertTrue(sounds.hold(2, file: file, from: 3_000, to: 4_000))
        var once: [Float] = []
        for _ in 0..<30 {
            once += try hear(0.05)
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        XCTAssertEqual(seconds(once).filter { $0 >= 0 }, [Int](repeating: 3, count: 10), "one second, the fourth, and nothing after it")
        XCTAssertFalse(sounds.hold(3, file: file, from: 2_000, to: 2_000), "an empty part")
    }
}
