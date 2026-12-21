import Darwin
import Foundation

@_cdecl("xdive_parakeet_ane_init")
public func xdive_parakeet_ane_init(_ modelDir: UnsafePointer<CChar>?) -> UnsafeMutableRawPointer? {
    guard let modelDir else {
        fputs("xdive_parakeet_ane_init: model_dir is NULL\n", stderr)
        return nil
    }
    let path = String(cString: modelDir)
    guard !path.isEmpty else {
        fputs("xdive_parakeet_ane_init: model_dir is empty\n", stderr)
        return nil
    }
    do {
        let engine = try ParakeetAneEngine(modelDirectory: path)
        return Unmanaged.passRetained(engine).toOpaque()
    } catch {
        fputs("xdive_parakeet_ane_init failed: \(error.localizedDescription)\n", stderr)
        return nil
    }
}

@_cdecl("xdive_parakeet_ane_transcribe_f32")
public func xdive_parakeet_ane_transcribe_f32(
    _ handle: UnsafeMutableRawPointer?,
    _ samples: UnsafePointer<Float>?,
    _ len: Int,
    _ outBuf: UnsafeMutablePointer<CChar>?,
    _ outCap: Int
) -> Int32 {
    guard let handle, let outBuf, outCap > 0, len >= 0 else {
        return -1
    }
    if len > 0 && samples == nil {
        return -1
    }
    let engine = Unmanaged<ParakeetAneEngine>.fromOpaque(handle).takeUnretainedValue()
    let buffer = UnsafeBufferPointer<Float>(start: samples, count: len)

    let transcript: String
    do {
        transcript = try engine.transcribe(samples: buffer)
    } catch {
        fputs("xdive_parakeet_ane_transcribe_f32 failed: \(error.localizedDescription)\n", stderr)
        outBuf[0] = 0
        return -2
    }

    let utf8 = Array(transcript.utf8)
    let maxPayload = outCap - 1
    var copyLen = min(utf8.count, maxPayload)
    // Ensure we never split a multi-byte UTF-8 sequence
    if copyLen < utf8.count {
        while copyLen > 0 && (utf8[copyLen] & 0xC0) == 0x80 {
            copyLen -= 1
        }
    }
    if copyLen > 0 {
        utf8.withUnsafeBufferPointer { src in
            guard let srcBase = src.baseAddress else { return }
            outBuf.withMemoryRebound(to: UInt8.self, capacity: outCap) { dst in
                dst.update(from: srcBase, count: copyLen)
            }
        }
    }
    outBuf[copyLen] = 0
    return Int32(min(copyLen, Int(Int32.max)))
}

@_cdecl("xdive_parakeet_ane_free")
public func xdive_parakeet_ane_free(_ handle: UnsafeMutableRawPointer?) {
    guard let handle else { return }
    Unmanaged<ParakeetAneEngine>.fromOpaque(handle).release()
}
