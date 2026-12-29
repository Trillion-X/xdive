import AVFoundation
import FluidAudio
import Foundation

/// Only a failure before any samples were offered can authorize another voice.
struct SynthesisBeforePlayback: Error {
    let receipt: Data
}

/// Speaks lines one after another, in the order asked. A stop ends the line playing and drops the ones waiting.
actor Speaker {
    private let kokoro: KokoroAneManager
    private let player: Player
    private var last: Task<Void, Never>?
    private var stops = 0
    private var making = 0
    private var rest: Task<Void, Never>?
    /// The sounds of lines that come next, the newest few, each for one saying.
    private var ready: [(line: String, parts: Task<[[Float]], Error>)] = []
    /// The line said now is still being made, and comes first.
    private var isBusy = false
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

    nonisolated func status(devices: Bool = false) -> [String: Any] { player.status(devices: devices) }
    nonisolated func pin(_ uid: String?) throws { try player.pin(uid) }

    /// Returns when the line has been heard, was stopped or lost its output: the receipt says which.
    func say(_ text: String, voice: String, speed: Float, volume: Float, whileListening: Bool, selection: Selection) async throws -> Data {
        let before = last
        let asked = stops
        let line = Task {
            await before?.value
            if player.begin(volume: volume, whileListening: whileListening, selection: selection, stopped: asked != stops) {
                do {
                    let made = try? await takeReady(voice, "\(voice) \(speed) \(text)")?.value
                    if asked == stops {
                        if let made {
                            for part in made {
                                guard player.add(part) else { break }
                            }
                        } else {
                            isBusy = true
                            defer { isBusy = false }
                            try await awake {
                                for try await part in kokoro.synthesizeStreaming(text: text, voice: voice, speed: speed) {
                                    guard asked == stops, player.add(part.samples) else { break }
                                }
                            }
                        }
                    }
                } catch {
                    if !player.synthesisFailed() {
                        throw SynthesisBeforePlayback(receipt: try player.receipt(voice: Voices.prefix + voice))
                    }
                }
                await player.finish()
            }
            return try player.receipt(voice: Voices.prefix + voice)
        }
        last = Task { _ = try? await line.value }
        return try await line.value
    }

    /// Makes a line that will be said soon, so nothing is silent before it.
    func makeReady(_ text: String, voice: String, speed: Float) {
        let line = "\(voice) \(speed) \(text)"
        guard !ready.contains(where: { $0.line == line }) else { return }
        let before = ready.last?.parts
        ready.append((line, Task {
            _ = try? await before?.value
            while isBusy { try await Task.sleep(for: .milliseconds(10)) }
            try Task.checkCancellation()
            return try await awake {
                var parts: [[Float]] = []
                for try await part in kokoro.synthesizeStreaming(text: text, voice: voice, speed: speed) {
                    try Task.checkCancellation()
                    parts.append(part.samples)
                }
                return parts
            }
        }))
        if ready.count > 8 { ready.removeFirst().parts.cancel() }
    }

    /// The sound of this line, if somebody has asked for it before. What the same voice was to say ahead of it isn't said anymore, and nobody waits
    /// until that is made.
    private func takeReady(_ voice: String, _ line: String) -> Task<[[Float]], Error>? {
        guard let at = ready.firstIndex(where: { $0.line == line }) else { return nil }
        let parts = ready[at].parts
        let old = ready[..<at].filter { $0.line.hasPrefix("\(voice) ") }
        old.forEach { $0.parts.cancel() }
        ready.removeAll { one in one.line == line || old.contains { $0.line == one.line } }
        return parts
    }

    func stop(fade: Double) {
        stops += 1
        player.stop(fade: fade)
    }

    nonisolated func setVolume(_ volume: Float) { player.setVolume(volume) }
}

/// Where sound can go. A test hands in its own, so nothing sounds and no device is touched.
struct Outputs: Sendable {
    var engine: @Sendable () -> AVAudioEngine = { AVAudioEngine() }
    var defaultID: @Sendable () -> UInt32? = { OutputDevice.defaultID }
    var find: @Sendable (_ uid: String) -> UInt32? = { OutputDevice.translate($0) }
    var info: @Sendable (_ id: UInt32, _ defaultID: UInt32?) -> [String: Any]? = { OutputDevice.deviceInfo($0, defaultID: $1) }
    /// The device an engine plays on, after putting it on another one when that is given.
    var current: @Sendable (_ engine: AVAudioEngine, _ bind: UInt32?) -> UInt32? = { OutputDevice.currentDevice($0, bind: $1) }
}

/// Plays 24 kHz sound in short slices. Counting the slices heard lets a line go on from the same word when the
/// speakers change (headphones in), which stops the engine. A line that began in somebody's ear never goes on in the room.
final class Player: @unchecked Sendable {
    private enum Trouble: Error { case gone, capture, spill, engine }

    private static let rate = 24_000.0
    private static let slice = 2_400
    /// How often one line looks for its output again, how long macOS gets to settle before each look, and when an output hangs.
    private static let looks = 3, settles = 0.1, hangs = 4.0
    private let queue = DispatchQueue(label: "ai.xdive.voice.player")
    private let format = AVAudioFormat(standardFormatWithSampleRate: Player.rate, channels: 1)!
    private let outputs: Outputs
    private(set) var engine: AVAudioEngine
    private var node = AVAudioPlayerNode()
    /// A voice is made at around -20 LUFS and a video at around -14, so at the same volume of the Mac a voice was a whisper beside it. Every line
    /// goes out through this: louder, and never over the edge.
    private var louder = Player.limiter()
    private static func limiter() -> AVAudioUnitEffect {
        AVAudioUnitEffect(audioComponentDescription: AudioComponentDescription(
            componentType: kAudioUnitType_Effect, componentSubType: kAudioUnitSubType_PeakLimiter,
            componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0))
    }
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

    private var observer: NSObjectProtocol?
    /// The person's own choice for every line, the device this line was asked for, and the one the engine was made for.
    private var preferred: String?, target: String?, bound: String?
    private var pinned = false
    private var privateOutput = false
    private var volume: Float = 1, whileListening = false
    private var generation = 0
    private var receiptState = PlaybackReceipt()
    private var active = false
    private var looked = 0, reopening = false, stale = false, watching = false

    init(muted: Bool, outputs: Outputs = Outputs()) {
        self.muted = muted
        self.outputs = outputs
        engine = outputs.engine()
        if !muted { attach() }
    }

    deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }

    private func attach() {
        engine.attach(node)
        engine.attach(louder)
        let graph = ObjectIdentifier(engine)
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) {
            [weak self] _ in self?.queue.async { [weak self] in
                guard let self, ObjectIdentifier(self.engine) == graph else { return }
                self.goOnAfterChange()
            }
        }
    }

    /// A new graph is the only reliable way off a device, and back to following the Mac's default.
    private func rebuild() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        engine.stop()
        engine = outputs.engine()
        node = AVAudioPlayerNode()
        louder = Self.limiter()
        attach()
        (bound, stale) = (target, false)
    }

    func status(devices: Bool) -> [String: Any] {
        queue.sync {
            let defaultID = outputs.defaultID()
            var info: [String: Any] = ["backend": muted ? "mute" : "coreaudio", "generation": generation,
                "target_uid": preferred as Any? ?? NSNull(), "held": false, "hold_resume": false]
            if devices {
                let all = OutputDevice.listOutputDevices(defaultID)
                info["fresh"] = true
                info["devices"] = all
                info["default_uid"] = all.first { $0["is_default"] as? Bool == true }?["device_uid"] ?? NSNull()
            }
            let id = if let preferred { outputs.find(preferred) } else { defaultID }
            let route = active ? receiptState.route : id.flatMap { outputs.info($0, defaultID) }
            info["output_route"] = route as Any? ?? NSNull()
            info["output_latency_ms"] = route?["output_latency_ms"] ?? NSNull()
            return info
        }
    }

    func pin(_ uid: String?) throws {
        try queue.sync {
            if let uid {
                guard let id = outputs.find(uid), OutputDevice.permits(outputs.info(id, outputs.defaultID()), target: uid, allowVirtual: true)
                else { throw Refusal(status: 409, why: "target_unavailable") }
            }
            preferred = uid
        }
    }

    /// False when the line may not or cannot play. The receipt says why.
    func begin(volume: Float, whileListening: Bool, selection: Selection, stopped: Bool = false) -> Bool {
        queue.sync {
            drop()
            receiptState = PlaybackReceipt(volume: volume)
            (self.volume, self.whileListening) = (volume, whileListening)
            target = selection.explicit ? selection.uid : preferred
            pinned = selection.pinned || (!selection.privateOutput && !selection.explicit && preferred != nil)
            privateOutput = selection.privateOutput
            looked = 0
            if stopped {
                receiptState.interrupted = "user_stop"
                return false
            }
            if selection.conflicts(with: preferred) {
                receiptState.error = "sticky_pin_conflict"
                return false
            }
            active = true
            if !muted { do { try prepare() } catch { end(error) } }
            return active
        }
    }

    /// Puts the engine on the device this line belongs on. Only our own output unit is told, never the Mac.
    private func prepare() throws {
        let main = outputs.defaultID()
        let wanted = if let target { outputs.find(target) } else { main }
        guard let id = wanted, let route = outputs.info(id, main), OutputDevice.permits(route, target: target, allowVirtual: true) else { throw Trouble.gone }
        guard OutputDevice.permits(route, target: target, allowVirtual: pinned || (!privateOutput && id == main)) else { throw Trouble.capture }
        guard OutputDevice.keepsPrivacy(route, of: receiptState.privateUID) else { throw Trouble.spill }
        if stale || bound != target || outputs.current(engine, nil) != id {
            rebuild()
            guard outputs.current(engine, target == nil ? nil : id) == id else { throw Trouble.gone }
        }
        node.volume = volume  // macOS applies it in the mixer, so after the limiter: half of it is half as loud
        let gain = Self.louderBy + (whileListening ? Self.turnedDownBy : 0)
        AudioUnitSetParameter(louder.audioUnit, kLimiterParam_PreGain, kAudioUnitScope_Global, 0, gain, 0)
    }

    private func open() throws {
        try prepare()
        if !engine.isRunning {
            engine.connect(node, to: louder, format: format)
            engine.connect(louder, to: engine.mainMixerNode, format: format)
            engine.mainMixerNode.outputVolume = 0.89
            do { try engine.start() } catch { throw Trouble.engine }
        }
        guard verified() else { throw Trouble.gone }
    }

    /// Whether the engine still plays where this line belongs, read back from macOS and kept for the receipt.
    private func verified() -> Bool {
        let main = outputs.defaultID()
        guard let id = outputs.current(engine, nil), target != nil || id == main, let route = outputs.info(id, main),
              OutputDevice.permits(route, target: target, allowVirtual: pinned || (!privateOutput && id == main)),
              OutputDevice.keepsPrivacy(route, of: receiptState.privateUID) else { return false }
        receiptState.see(route)
        return true
    }

    /// Looks for the output again, a few times, and goes on from the slice that was not heard to its end.
    private func recover(_ why: Error) {
        guard active, !muted, !reopening else { return }
        round += 1
        node.stop()
        engine.stop()
        stale = true
        if receiptState.rendered > 0 { receiptState.changed = true }
        guard looked < Self.looks else { return end(why) }
        looked += 1
        reopening = true
        let round = self.round
        queue.asyncAfter(deadline: .now() + Self.settles) { [weak self] in
            guard let self, self.active, round == self.round else { return }
            self.reopening = false
            do {
                try self.open()
                self.schedule(from: self.heard)
            } catch { self.recover(error) }
        }
    }

    private func end(_ why: Error) {
        switch why as? Trouble {
        case .capture: receiptState.error = "virtual_unpinned"
        case .engine: (receiptState.error, receiptState.interrupted) = ("engine_start_failed", "error")
        case .spill: (receiptState.error, receiptState.interrupted) = ("private_output_lost", "device_disconnect")
        default: (receiptState.error, receiptState.interrupted) = (target == nil ? "output_unavailable" : "target_unavailable", "device_disconnect")
        }
        receiptState.route = nil  // what it was before says nothing about now
        active = false
        drop()
        engine.stop()
    }

    func synthesisFailed() -> Bool {
        queue.sync {
            guard active else { return true }
            receiptState.error = "synthesis_failed"
            guard receiptState.expected > 0 else { active = false; return false }
            return true
        }
    }

    /// False when the line is over: stopped, or without an output.
    func add(_ samples: [Float]) -> Bool {
        queue.sync {
            guard active, !samples.isEmpty else { return active }
            let from = slices.count
            receiptState.expected += samples.count
            slices += stride(from: 0, to: samples.count, by: Self.slice).map {
                samples[$0..<min($0 + Self.slice, samples.count)]
            }
            if muted {
                schedule(from: from)
            } else if reopening {
                // It is scheduled with the rest once the output is back.
            } else if heard < from {
                if engine.isRunning, verified() { schedule(from: from) } else { recover(Trouble.gone) }
            } else {
                do {
                    try open()
                    schedule(from: from)
                } catch { recover(error) }
            }
            return active
        }
    }

    func receipt(voice: String) throws -> Data {
        try queue.sync {
            active = false
            defer { drop() }
            return try receiptState.data(voice: voice, muted: muted, target: target)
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
            generation += 1
            guard active else { return }
            receiptState.interrupted = "user_stop"
            let volume = node.volume
            for step in stride(from: 9, through: 0, by: -1) where heard < slices.count && !muted {
                node.volume = volume * Float(step) / 10
                Thread.sleep(forTimeInterval: min(max(fade, 0), 0.3) / 10)
            }
            active = false
            drop()
        }
    }

    func setVolume(_ volume: Float) {
        queue.async {
            self.volume = volume
            self.node.volume = volume
            self.receiptState.minVolume = min(self.receiptState.minVolume, volume)
        }
    }

    private func drop() {
        round += 1
        slices = []
        heard = 0
        reopening = false
        mutedEnd = .now()
        if !muted { node.stop() }
        checkDone()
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
            // Offline rendering has no hardware presentation clock. Count what the engine
            // rendered there, and wait for actual playback on every live output.
            let completed: AVAudioPlayerNodeCompletionCallbackType = engine.isInManualRenderingMode ? .dataRendered : .dataPlayedBack
            node.scheduleBuffer(buffer, completionCallbackType: completed) { _ in
                self.queue.async { self.sliceHeard(round) }
            }
        }
        if !muted {
            node.play()
            watch()
        }
    }

    private func sliceHeard(_ round: Int) {
        guard round == self.round, active, heard < slices.count else { return }
        if !muted {
            // An engine that has stopped gives its slices back unheard.
            guard engine.isRunning, verified() else { return recover(Trouble.gone) }
            receiptState.hear(slices[heard].count)
        }
        heard += 1
        checkDone()
    }

    /// An output that hangs says nothing by itself, and would hold up this line and every one after it.
    private func watch() {
        guard !watching else { return }
        watching = true
        let round = self.round, heard = self.heard
        queue.asyncAfter(deadline: .now() + Self.hangs) { [weak self] in
            guard let self else { return }
            self.watching = false
            guard self.active, self.heard < self.slices.count else { return }
            if round == self.round, heard == self.heard { self.recover(Trouble.gone) } else { self.watch() }
        }
    }

    private func checkDone() {
        guard heard >= slices.count else { return }
        if let waiting {
            active = false  // heard to its end: a stop from now on is not about this line
            self.waiting = nil
            waiting.resume()
        }
        // An idle engine keeps the speakers, and AirPods on another device, busy.
        let round = self.round
        queue.asyncAfter(deadline: .now() + 5) {
            if round == self.round, self.heard >= self.slices.count { self.engine.stop() }
        }
    }

    private func goOnAfterChange() {
        guard active, heard < slices.count, !engine.isRunning || !verified() else { return }
        recover(Trouble.gone)
    }
}
