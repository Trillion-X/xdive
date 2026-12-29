import AVFoundation
import Testing
@testable import xdive_voice

/// A Mac whose devices exist only here: its engines render into memory, so nothing sounds and no device is touched.
final class PretendMac: @unchecked Sendable {
    static let format = AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1)!
    static let room: UInt32 = 1, airpods: UInt32 = 2, jack: UInt32 = 3, call: UInt32 = 4
    private static func row(_ uid: String, _ kind: String, _ sink: String = "physical_shared", private isPrivate: Bool = false) -> [String: Any] {
        ["device_uid": uid, "route_kind": kind, "sink_class": sink, "may_be_private": isPrivate, "is_virtual": kind == "virtual",
         "alive": true, "system_muted": false, "system_volume": Float(0.5)]
    }
    private let lock = NSLock()
    private var devices = [room: row("room", "builtin"), airpods: row("airpods", "bluetooth", private: true),
                           jack: row("jack", "builtin", "physical_personal", private: true), call: row("call", "virtual", "virtual_capture")]
    private var main: UInt32
    private var engines: [(engine: AVAudioEngine, on: UInt32)] = []

    init(main: UInt32 = PretendMac.room) { self.main = main }

    private func locked<T>(_ work: () -> T) -> T { lock.withLock(work) }
    var made: Int { locked { engines.count } }

    var outputs: Outputs {
        Outputs(engine: {
            let engine = AVAudioEngine()
            try! engine.enableManualRenderingMode(.offline, format: Self.format, maximumFrameCount: 240)
            self.locked { self.engines.append((engine, self.main)) }
            return engine
        }, defaultID: { self.locked { self.main } },
        find: { uid in self.locked { self.devices.first { $0.value["device_uid"] as? String == uid }?.key } },
        info: { id, _ in self.locked { self.devices[id] } },
        current: { engine, bind in self.locked {
            guard let at = self.engines.firstIndex(where: { $0.engine === engine }) else { return nil }
            if let bind { self.engines[at].on = bind }
            return self.engines[at].on
        } })
    }

    func mute(_ id: UInt32) { locked { devices[id]!["system_muted"] = true } }

    /// As macOS does it: the device is another one, the engine has stopped, and its owner is told.
    func goOver(to id: UInt32, gone: UInt32? = nil, telling player: Player? = nil) {
        Thread.sleep(forTimeInterval: 0.05)  // what was rendered so far has been counted
        locked {
            main = id
            if let gone { devices[gone] = nil }
        }
        guard let engine = player?.engine else { return }
        engine.stop()
        NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: engine)
    }
}

/// What the player would send to the speakers, as numbers. Nothing sounds: `swift test` in this folder.
struct PlayerTests {
    private static let format = PretendMac.format
    /// Two seconds that reach the edge once they are made louder, as the loud syllables of a voice do.
    private static let tone = (0..<48_000).map { 0.5 * sin(2 * Float.pi * 300 * Float($0) / 24_000) }

    /// Half a second into a line.
    private func speaking(at volume: Float = 1, whileListening: Bool = false, with one: Player? = nil, on mac: PretendMac = PretendMac(),
                          to uid: String? = nil) throws -> Player {
        let player = one ?? Player(muted: false, outputs: mac.outputs)
        #expect(player.begin(volume: volume, whileListening: whileListening,
                             selection: try Selection(uid.map { ["target_uid": $0, "user_pinned": true] as [String: Any] } ?? [:])))
        #expect(player.add(Self.tone))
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

    /// Renders until the line is over, and says what its receipt says.
    private func heardOut(_ player: Player) async throws -> [String: Any] {
        for _ in 0..<250 where player.engine.isRunning { _ = try next(player) }
        await player.finish()
        return try #require(JSONSerialization.jsonObject(with: player.receipt(voice: "test")) as? [String: Any])
    }
    private let aMoment = Duration.milliseconds(250)

    @Test func headphonesPutInTakeTheLineOverFromTheSameWordAndAsLoud() async throws {
        let mac = PretendMac(), player = try speaking(at: 0.5, whileListening: true, on: mac), before = try next(player)
        mac.goOver(to: PretendMac.airpods, telling: player)
        #expect(player.add(Array(Self.tone.prefix(4_800))), "words made while the output changes are kept")
        try await Task.sleep(for: aMoment)
        for _ in 0..<20 { _ = try next(player) }
        #expect(abs(try next(player) / before - 1) < 0.05)
        let receipt = try await heardOut(player)
        #expect(receipt["rendered_frames"] as? Int == 52_800)
        #expect(receipt["expected_frames"] as? Int == 52_800)
        #expect(receipt["route_changed_mid_utterance"] as? Bool == true)
        #expect((receipt["output_route"] as? [String: Any])?["device_uid"] as? String == "airpods")
        #expect(receipt["audible"] as? Bool == true)
    }

    @Test(arguments: [PretendMac.airpods, PretendMac.jack]) func whatBeganInAnEarNeverGoesOnInTheRoom(ear: UInt32) async throws {
        let mac = PretendMac(main: ear), player = try speaking(on: mac)
        mac.goOver(to: PretendMac.room, gone: ear, telling: player)
        try await Task.sleep(for: .milliseconds(700))
        #expect(!player.engine.isRunning)
        #expect(!player.add(Self.tone), "the rest of the line is not made any more")
        let receipt = try await heardOut(player)
        #expect(receipt["error_code"] as? String == "private_output_lost")
        #expect(receipt["interrupted_by"] as? String == "device_disconnect")
        #expect(receipt["output_route"] is NSNull)
        #expect(receipt["audible"] as? Bool == false)
        let rendered = try #require(receipt["rendered_frames"] as? Int)
        #expect(rendered > 0 && rendered < 48_000)
        // The next line is a new one, and goes where the Mac plays now.
        #expect(try await heardOut(speaking(with: player))["audible"] as? Bool == true)
    }

    @Test func airPodsGoOnInTheJack() async throws {
        let mac = PretendMac(main: PretendMac.airpods), player = try speaking(on: mac)
        mac.goOver(to: PretendMac.jack, gone: PretendMac.airpods, telling: player)
        try await Task.sleep(for: aMoment)
        #expect(try await heardOut(player)["audible"] as? Bool == true)
    }

    @Test func aPinnedOutputThatGoesAwayIsNotReplacedAndLeavesNothingBehind() async throws {
        let mac = PretendMac(), player = try speaking(on: mac, to: "airpods")
        mac.goOver(to: PretendMac.room, gone: PretendMac.airpods, telling: player)
        let lost = try await heardOut(player)
        #expect(lost["error_code"] as? String == "target_unavailable")
        #expect(lost["audible"] as? Bool == false)
        let next = try await heardOut(speaking(with: player))
        #expect((next["output_route"] as? [String: Any])?["device_uid"] as? String == "room")
        #expect(next["route_changed_mid_utterance"] as? Bool == false)
    }

    @Test func aDefaultThatMovedBetweenTwoLinesIsFollowed() async throws {
        let mac = PretendMac(), player = Player(muted: false, outputs: mac.outputs)
        _ = try await heardOut(speaking(with: player))
        mac.goOver(to: PretendMac.airpods)
        let receipt = try await heardOut(speaking(with: player))
        #expect((receipt["output_route"] as? [String: Any])?["device_uid"] as? String == "airpods")
        #expect(mac.made == 2)
    }

    @Test func aCallIsNotSpokenIntoUnlessItIsPinned() async throws {
        let mac = PretendMac(main: PretendMac.call), player = Player(muted: false, outputs: mac.outputs)
        #expect(!player.begin(volume: 1, whileListening: false, selection: try Selection([:])))
        let refused = try await heardOut(player)
        #expect(refused["error_code"] as? String == "virtual_unpinned")
        #expect(refused["interrupted_by"] is NSNull, "nothing was disconnected")
        #expect(try await heardOut(speaking(with: player, to: "call"))["audible"] as? Bool == true)
    }

    @Test func aStopWhileTheOutputIsLookedForEndsTheLineForGood() async throws {
        let mac = PretendMac(), player = try speaking(on: mac)
        mac.goOver(to: PretendMac.airpods, telling: player)
        try await Task.sleep(for: .milliseconds(30))
        player.stop(fade: 0)
        try await Task.sleep(for: aMoment)
        #expect(!player.engine.isRunning)
        let receipt = try await heardOut(player)
        #expect(receipt["stopped"] as? Bool == true)
        #expect(receipt["error"] is NSNull)
    }

    @Test func aStopAfterTheLastWordIsNotAboutThisLine() async throws {
        let player = try speaking()
        for _ in 0..<250 { _ = try next(player) }
        await player.finish()
        player.stop(fade: 0)
        let receipt = try await heardOut(player)
        #expect(receipt["stopped"] as? Bool == false)
        #expect(receipt["audible"] as? Bool == true)
    }

    @Test func wordsSpokenIntoAMutedMacAreNotCalledHeard() async throws {
        let mac = PretendMac(), player = try speaking(on: mac)
        mac.mute(PretendMac.room)
        let receipt = try await heardOut(player)
        #expect(receipt["rendered_frames"] as? Int == 48_000)
        #expect(try #require(receipt["silenced_frames"] as? Int) > 24_000)
        #expect(receipt["audible_reason"] as? String == "system_muted")
    }
}
