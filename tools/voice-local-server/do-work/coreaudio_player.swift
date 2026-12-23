// tools/voice-local-server/do-work/coreaudio_player.swift
//
// Persistent non-blocking CoreAudio / AVFoundation audio player for tools/voice-local-server.
// Replaces per-sentence blocking `/usr/bin/afplay` subprocesses with one warm AVAudioEngine +
// AVAudioPlayerNode daemon controlled over newline-delimited JSON on stdin/stdout:
//
//   stdin:
//     {"op":"play","id":1,"file":"/path/to/line.wav","volume":0.5}
//     {"op":"volume","volume":0.5}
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

    /// Reads live CoreAudio output route metadata and hardware latency in milliseconds (V8.1).
    func outputRouteInfo() -> [String: Any] {
        var devId = AudioDeviceID(kAudioObjectUnknown)
        var propSize = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let presentationMs = (engine.outputNode.presentationLatency * 1000.0 * 100.0).rounded() / 100.0
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &propSize, &devId) == noErr,
              devId != AudioDeviceID(kAudioObjectUnknown) else {
            return ["output_latency_ms": presentationMs, "route_kind": "unknown"]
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
            return ["device_id": Int(devId), "output_latency_ms": presentationMs, "route_kind": "unknown"]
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

        var nameRef: Unmanaged<CFString>?
        var nameSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var nameAddr = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let deviceName: String
        let nameStatus = withUnsafeMutablePointer(to: &nameRef) { ptr in
            AudioObjectGetPropertyData(devId, &nameAddr, 0, nil, &nameSize, ptr)
        }
        if nameStatus == noErr, let cfName = nameRef?.takeRetainedValue() {
            deviceName = cfName as String
        } else {
            deviceName = "device-\(devId)"
        }

        var transportRaw: UInt32 = 0
        var tranSize = UInt32(MemoryLayout<UInt32>.size)
        var tranAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let transport: String
        if AudioObjectGetPropertyData(devId, &tranAddr, 0, nil, &tranSize, &transportRaw) == noErr {
            let bytes: [UInt8] = [
                UInt8((transportRaw >> 24) & 0xff),
                UInt8((transportRaw >> 16) & 0xff),
                UInt8((transportRaw >> 8) & 0xff),
                UInt8(transportRaw & 0xff),
            ]
            transport = String(bytes: bytes, encoding: .ascii) ?? "unkn"
        } else {
            transport = "unkn"
        }
        let routeKind: String
        switch transport.lowercased() {
        case "bltn": routeKind = "builtin"
        case "blue": routeKind = "bluetooth"
        case "blea": routeKind = "bluetooth_le"
        case "usb ": routeKind = "usb"
        case "virt": routeKind = "virtual"
        case "hdmi": routeKind = "hdmi"
        case "dprt": routeKind = "displayport"
        case "airp": routeKind = "airplay"
        case "grup", "agg ": routeKind = "aggregate"
        default: routeKind = transport.trimmingCharacters(in: .whitespaces)
        }

        var streamLatencyFrames: UInt32 = 0
        var streamsSize: UInt32 = 0
        var streamsAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectGetPropertyDataSize(devId, &streamsAddr, 0, nil, &streamsSize) == noErr, streamsSize >= UInt32(MemoryLayout<AudioStreamID>.size) {
            let count = Int(streamsSize) / MemoryLayout<AudioStreamID>.size
            var streams = [AudioStreamID](repeating: 0, count: count)
            if AudioObjectGetPropertyData(devId, &streamsAddr, 0, nil, &streamsSize, &streams) == noErr, let first = streams.first {
                var sVal: UInt32 = 0
                var sSize = UInt32(MemoryLayout<UInt32>.size)
                var sAddr = AudioObjectPropertyAddress(
                    mSelector: kAudioStreamPropertyLatency,
                    mScope: kAudioObjectPropertyScopeGlobal,
                    mElement: kAudioObjectPropertyElementMain
                )
                if AudioObjectGetPropertyData(first, &sAddr, 0, nil, &sSize, &sVal) == noErr {
                    streamLatencyFrames = sVal
                }
            }
        }

        let devFrames = frames(kAudioDevicePropertyLatency)
        let safetyFrames = frames(kAudioDevicePropertySafetyOffset)
        let bufferFrames = frames(kAudioDevicePropertyBufferFrameSize)
        let totalFrames = Double(devFrames + safetyFrames + bufferFrames + streamLatencyFrames)
        let hwMs = (totalFrames / sampleRate) * 1000.0
        let totalMs = ((hwMs > 0 ? hwMs : presentationMs) * 100.0).rounded() / 100.0
        return [
            "device_id": Int(devId),
            "device_name": deviceName,
            "transport": transport,
            "route_kind": routeKind,
            "sample_rate_hz": sampleRate,
            "device_latency_frames": Int(devFrames),
            "safety_offset_frames": Int(safetyFrames),
            "buffer_frames": Int(bufferFrames),
            "stream_latency_frames": Int(streamLatencyFrames),
            "output_latency_ms": totalMs,
        ]
    }

    func outputLatencyMs() -> Double {
        return (outputRouteInfo()["output_latency_ms"] as? Double) ?? 0.0
    }

    func handle(_ msg: [String: Any]) {
        guard let op = msg["op"] as? String else { return }
        switch op {
        case "play":
            guard let id = msg["id"] as? Int, let path = msg["file"] as? String else {
                emit(["event": "error", "error": "play requires numeric id and file path"])
                return
            }
            player.volume = (msg["volume"] as? NSNumber)?.floatValue ?? 1
            play(id: id, path: path)
        case "volume":
            player.volume = (msg["volume"] as? NSNumber)?.floatValue ?? 1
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
            let route = outputRouteInfo()
            emit(["event": "latency", "output_latency_ms": route["output_latency_ms"] ?? 0.0, "output_route": route])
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
            let route = outputRouteInfo()
            emit(["event": "started", "id": id, "output_latency_ms": route["output_latency_ms"] ?? 0.0, "output_route": route])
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
        let route = outputRouteInfo()
        emit(["event": "ready", "output_latency_ms": route["output_latency_ms"] ?? 0.0, "output_route": route])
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
