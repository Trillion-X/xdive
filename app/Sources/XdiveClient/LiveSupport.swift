import AVFoundation
import AppKit
import XdiveCore

extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

/// Plays the live agent's voice (PCM16 24 kHz mono chunks) as it streams in.
public final class VoicePlayer {
    let engine = AVAudioEngine()
    let node = AVAudioPlayerNode()
    let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24_000, channels: 1, interleaved: false)!
    var started = false
    public var onLevel: ((Double) -> Void)?

    private let targetUID: String?
    private let skipVirtualCapture: Bool

    public init(targetUID: String? = nil, skipVirtualCapture: Bool = true) {
        self.targetUID = targetUID
        self.skipVirtualCapture = skipVirtualCapture
        engine.attach(node)
    }

    private func acceptsOutput() -> Bool {
        let route = OutputDevice.route(engine)
        let followsDefault = targetUID == nil && route?["is_default"] as? Bool == true
        return OutputDevice.permits(route, target: targetUID, allowVirtual: followsDefault || !skipVirtualCapture)
    }

    public func play(_ pcm: Data) { play(pcm, completion: nil) }

    func play(_ pcm: Data, completion: AVAudioNodeCompletionHandler?) {
        var scheduled = false
        defer { if !scheduled { completion?() } }
        let n = pcm.count / 2
        guard n > 0, let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n)) else { return }
        buf.frameLength = AVAudioFrameCount(n)
        var samples = [Int16](repeating: 0, count: n)
        _ = samples.withUnsafeMutableBytes { pcm.copyBytes(to: $0) }
        let dst = buf.floatChannelData![0]
        for i in 0..<n { dst[i] = Float(Int16(littleEndian: samples[i])) / 32768 }
        onLevel?(AudioLevel.level(samples))
        if started && (!engine.isRunning || !acceptsOutput()) { stop() }
        if !started {
            if let targetUID {
                guard let id = OutputDevice.translate(targetUID),
                      OutputDevice.currentDevice(engine, bind: id) == id else { return }
            }
            guard acceptsOutput() else { return }
            engine.connect(node, to: engine.mainMixerNode, format: format)
            do { try engine.start() } catch { return }
            guard acceptsOutput() else { engine.stop(); return }
            node.play()
            started = true
        }
        scheduled = true
        node.scheduleBuffer(buf, completionHandler: completion)
    }

    /// Barge-in: drop whatever is still queued.
    public func flush() {
        guard started else { return }
        node.stop()
        guard acceptsOutput(), engine.isRunning else { stop(); return }
        node.play()
    }

    public func stop() {
        guard started else { return }
        node.stop()
        engine.stop()
        started = false
    }
}
