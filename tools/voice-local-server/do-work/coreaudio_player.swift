// tools/voice-local-server/do-work/coreaudio_player.swift
//
// Persistent non-blocking CoreAudio / AVFoundation audio player for tools/voice-local-server.
// Replaces per-sentence blocking `/usr/bin/afplay` subprocesses with one warm AVAudioEngine +
// AVAudioPlayerNode daemon controlled over newline-delimited JSON on stdin/stdout:
//
//   stdin:
//     {"op":"play","id":1,"file":"/path/to/line.wav"}
//     {"op":"hold"}
//     {"op":"resume"}
//     {"op":"stop"}
//     {"op":"latency"}
//     {"op":"quit"}
//
//   stdout:
//     {"event":"ready","output_latency_ms":...}
//     {"event":"started","id":1,"output_latency_ms":...}
//     {"event":"done","id":1,"stopped":false}
//     {"event":"held","held":true}
//     {"event":"resumed","held":false}
//     {"event":"stopped"}
//     {"event":"latency","output_latency_ms":...}

import AVFoundation
import CoreAudio
import Foundation

final class CoreAudioPlayerDaemon {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let queue = DispatchQueue(label: "ai.xdive.voice-local-server.coreaudio")
    private var attached = false
    private var activeId: Int?
    private var held = false
    private var generation: UInt64 = 0

    init() {
        engine.attach(player)
        attached = true
    }

    private func emit(_ payload: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
              var line = String(data: data, encoding: .utf8) else { return }
        line.append("\n")
        if let bytes = line.data(using: .utf8) {
            FileHandle.standardOutput.write(bytes)
        }
    }

    /// Reads live CoreAudio output latency in milliseconds from the default output device and AVAudioEngine.
    func outputLatencyMs() -> Double {
        var devId = AudioDeviceID(kAudioObjectUnknown)
        var propSize = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var totalMs = engine.outputNode.presentationLatency * 1000.0
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &propSize, &devId) == noErr,
              devId != AudioDeviceID(kAudioObjectUnknown) else {
            return (totalMs * 100.0).rounded() / 100.0
        }

        var sampleRate: Float64 = 0
        var srSize = UInt32(MemoryLayout<Float64>.size)
        var srAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(devId, &srAddr, 0, nil, &srSize, &sampleRate) == noErr,
              sampleRate > 0 else {
            return (totalMs * 100.0).rounded() / 100.0
        }

        func frames(_ selector: AudioObjectPropertySelector) -> UInt32 {
            var value: UInt32 = 0
            var size = UInt32(MemoryLayout<UInt32>.size)
            var p = AudioObjectPropertyAddress(
                mSelector: selector,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
            return AudioObjectGetPropertyData(devId, &p, 0, nil, &size, &value) == noErr ? value : 0
        }

        let hwFrames = Double(
            frames(kAudioDevicePropertyLatency)
                + frames(kAudioDevicePropertySafetyOffset)
                + frames(kAudioDevicePropertyBufferFrameSize)
        )
        let hwMs = (hwFrames / sampleRate) * 1000.0
        if hwMs > 0 { totalMs = hwMs }
        return (totalMs * 100.0).rounded() / 100.0
    }

    func handle(_ msg: [String: Any]) {
        guard let op = msg["op"] as? String else { return }
        switch op {
        case "play":
            guard let id = msg["id"] as? Int, let path = msg["file"] as? String else {
                emit(["event": "error", "error": "play requires numeric id and file path"])
                return
            }
            play(id: id, path: path)
        case "hold":
            held = true
            if player.isPlaying { player.pause() }
            emit(["event": "held", "held": true])
        case "resume":
            held = false
            if activeId != nil && !player.isPlaying {
                if !engine.isRunning { try? engine.start() }
                player.play()
            }
            emit(["event": "resumed", "held": false])
        case "stop":
            stopCurrent()
            emit(["event": "stopped"])
        case "latency":
            emit(["event": "latency", "output_latency_ms": outputLatencyMs()])
        case "quit":
            stopCurrent()
            engine.stop()
            exit(0)
        default:
            emit(["event": "error", "error": "unknown op: \(op)"])
        }
    }

    private func play(id: Int, path: String) {
        if let prev = activeId {
            generation &+= 1
            player.stop()
            player.reset()
            activeId = nil
            emit(["event": "done", "id": prev, "stopped": true])
        }
        let url = URL(fileURLWithPath: path)
        do {
            let file = try AVAudioFile(forReading: url)
            if attached {
                engine.disconnectNodeOutput(player)
            }
            engine.connect(player, to: engine.mainMixerNode, format: file.processingFormat)
            if !engine.isRunning {
                engine.prepare()
                try engine.start()
            }
            generation &+= 1
            let myGen = generation
            activeId = id
            player.scheduleFile(file, at: nil, completionCallbackType: .dataPlayedBack) { [weak self] _ in
                self?.queue.async {
                    guard let self, self.generation == myGen, self.activeId == id else { return }
                    self.activeId = nil
                    self.emit(["event": "done", "id": id, "stopped": false])
                }
            }
            if !held {
                player.play()
            }
            emit(["event": "started", "id": id, "output_latency_ms": outputLatencyMs()])
        } catch {
            activeId = nil
            emit(["event": "done", "id": id, "stopped": false, "error": error.localizedDescription])
        }
    }

    private func stopCurrent() {
        held = false
        generation &+= 1
        let prev = activeId
        activeId = nil
        player.stop()
        player.reset()
        if let prev {
            emit(["event": "done", "id": prev, "stopped": true])
        }
    }

    func run() {
        emit(["event": "ready", "output_latency_ms": outputLatencyMs()])
        while let line = readLine(strippingNewline: true) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            guard let data = trimmed.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                queue.sync { emit(["event": "error", "error": "invalid json"]) }
                continue
            }
            queue.sync { handle(obj) }
        }
        queue.sync {
            stopCurrent()
            engine.stop()
        }
    }
}

CoreAudioPlayerDaemon().run()
