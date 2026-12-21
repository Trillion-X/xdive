@preconcurrency import AVFoundation
import Foundation
import XdiveParakeetAne

struct Args {
    var modelDir: String = ""
    var wavPath: String = ""
    var runs: Int = 5
}

func parseArgs() -> Args? {
    var args = Args()
    var it = CommandLine.arguments.dropFirst().makeIterator()
    while let flag = it.next() {
        switch flag {
        case "--model-dir":
            guard let v = it.next() else { return nil }
            args.modelDir = v
        case "--wav":
            guard let v = it.next() else { return nil }
            args.wavPath = v
        case "--runs":
            guard let v = it.next(), let n = Int(v), n > 0 else { return nil }
            args.runs = n
        default:
            fputs("Unknown argument: \(flag)\n", stderr)
            return nil
        }
    }
    guard !args.modelDir.isEmpty, !args.wavPath.isEmpty else { return nil }
    return args
}

func loadWavMono16kFloat32(path: String) throws -> [Float] {
    let url = URL(fileURLWithPath: path)
    let file = try AVAudioFile(forReading: url)
    let srcFormat = file.processingFormat
    guard let dstFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: 16_000,
        channels: 1,
        interleaved: false
    ) else {
        throw NSError(domain: "ParakeetAneBench", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to build target audio format"])
    }

    let frameCount = AVAudioFrameCount(file.length)
    guard let srcBuf = AVAudioPCMBuffer(pcmFormat: srcFormat, frameCapacity: frameCount) else {
        throw NSError(domain: "ParakeetAneBench", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to allocate input PCM buffer"])
    }
    try file.read(into: srcBuf)

    if srcFormat.sampleRate == 16_000 && srcFormat.channelCount == 1, let ch = srcBuf.floatChannelData {
        return Array(UnsafeBufferPointer(start: ch[0], count: Int(srcBuf.frameLength)))
    }

    guard let converter = AVAudioConverter(from: srcFormat, to: dstFormat) else {
        throw NSError(domain: "ParakeetAneBench", code: 3, userInfo: [NSLocalizedDescriptionKey: "Failed to create AVAudioConverter"])
    }
    let ratio = 16_000.0 / srcFormat.sampleRate
    let outCapacity = AVAudioFrameCount(ceil(Double(srcBuf.frameLength) * ratio)) + 64
    guard let dstBuf = AVAudioPCMBuffer(pcmFormat: dstFormat, frameCapacity: outCapacity) else {
        throw NSError(domain: "ParakeetAneBench", code: 4, userInfo: [NSLocalizedDescriptionKey: "Failed to allocate output PCM buffer"])
    }

    final class InputState: @unchecked Sendable {
        var supplied = false
    }
    let state = InputState()
    var convError: NSError?
    let status = converter.convert(to: dstBuf, error: &convError) { _, outStatus in
        if state.supplied {
            outStatus.pointee = .endOfStream
            return nil
        }
        state.supplied = true
        outStatus.pointee = .haveData
        return srcBuf
    }
    if status == .error, let err = convError {
        throw err
    }
    guard let ch = dstBuf.floatChannelData else {
        throw NSError(domain: "ParakeetAneBench", code: 5, userInfo: [NSLocalizedDescriptionKey: "Converter produced no float channel data"])
    }
    return Array(UnsafeBufferPointer(start: ch[0], count: Int(dstBuf.frameLength)))
}

guard let args = parseArgs() else {
    fputs("Usage: parakeet-ane-bench --model-dir <path> --wav <path> [--runs N]\n", stderr)
    exit(2)
}

do {
    let samples = try loadWavMono16kFloat32(path: args.wavPath)
    let durationSec = Double(samples.count) / 16_000.0
    print(String(format: "audio: %d samples (%.3f s) @ 16 kHz mono", samples.count, durationSec))

    let tLoadStart = DispatchTime.now()
    guard let handle = args.modelDir.withCString({ xdive_parakeet_ane_init($0) }) else {
        fputs("Failed to initialize Parakeet ANE engine\n", stderr)
        exit(1)
    }
    let coldLoadMs = Double(DispatchTime.now().uptimeNanoseconds - tLoadStart.uptimeNanoseconds) / 1_000_000.0
    defer { xdive_parakeet_ane_free(handle) }
    print(String(format: "cold_load_ms: %.2f", coldLoadMs))

    var outBuf = [CChar](repeating: 0, count: 65536)
    var timingsMs: [Double] = []
    var lastText = ""

    for i in 1...args.runs {
        let t0 = DispatchTime.now()
        let bytesWritten = samples.withUnsafeBufferPointer { buf in
            outBuf.withUnsafeMutableBufferPointer { out in
                xdive_parakeet_ane_transcribe_f32(handle, buf.baseAddress, buf.count, out.baseAddress, out.count)
            }
        }
        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - t0.uptimeNanoseconds) / 1_000_000.0
        guard bytesWritten >= 0 else {
            fputs("Transcription failed on run \(i) with code \(bytesWritten)\n", stderr)
            exit(1)
        }
        let text = outBuf.withUnsafeBufferPointer { ptr -> String in
            guard let base = ptr.baseAddress else { return "" }
            return String(cString: base)
        }
        timingsMs.append(elapsedMs)
        lastText = text
        let rtfx = durationSec / (elapsedMs / 1000.0)
        print(String(format: "run %d: %.2f ms (%.1fx RTF) | \"%@\"", i, elapsedMs, rtfx, text))
    }

    let sorted = timingsMs.sorted()
    let minMs = sorted[0]
    let medianMs = sorted[sorted.count / 2]
    let maxMs = sorted[sorted.count - 1]
    print(String(format: "summary: min=%.2f ms median=%.2f ms max=%.2f ms transcript=\"%@\"", minMs, medianMs, maxMs, lastText))
} catch {
    fputs("Error: \(error.localizedDescription)\n", stderr)
    exit(1)
}
