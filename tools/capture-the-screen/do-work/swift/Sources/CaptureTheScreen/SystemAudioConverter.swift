import AVFoundation
import CoreMedia
import Foundation

/// Output format configuration for converted system-audio chunks.
public struct SystemAudioFormat: Equatable, Sendable {
    public let sampleRate: Double
    public let channels: UInt32
    public let chunkDurationMs: Int

    public init(sampleRate: Double, channels: UInt32, chunkDurationMs: Int) {
        self.sampleRate = max(8_000, sampleRate)
        self.channels = max(1, channels)
        self.chunkDurationMs = max(1, chunkDurationMs)
    }

    /// 16 kHz mono Int16 LE PCM in 40 ms frames (640 samples = 1,280 bytes per chunk).
    public static let sttMono16k = SystemAudioFormat(sampleRate: 16_000, channels: 1, chunkDurationMs: 40)

    /// 48 kHz stereo Int16 LE PCM in 20 ms frames (960 frames = 1,920 samples = 3,840 bytes per chunk).
    public static let stereo48k = SystemAudioFormat(sampleRate: 48_000, channels: 2, chunkDurationMs: 20)

    /// Number of frames (per channel) in one emitted chunk.
    public var framesPerChunk: Int {
        max(1, Int((sampleRate * Double(chunkDurationMs) / 1000.0).rounded()))
    }

    /// Total interleaved Int16 sample count in one emitted chunk.
    public var samplesPerChunk: Int {
        framesPerChunk * Int(channels)
    }

    /// Total byte count in one emitted Int16 LE chunk.
    public var bytesPerChunk: Int {
        samplesPerChunk * MemoryLayout<Int16>.size
    }
}

/// One fixed-duration PCM16 little-endian audio chunk produced by `SystemAudioConverter`.
public struct SystemAudioChunk: Equatable, Sendable {
    public let pcm16LE: Data
    public let sampleRate: Int
    public let channels: Int
    public let hostTimeNs: UInt64
    public let rmsDbfs: Double
    public let seq: UInt32

    public init(
        pcm16LE: Data,
        sampleRate: Int,
        channels: Int,
        hostTimeNs: UInt64,
        rmsDbfs: Double,
        seq: UInt32
    ) {
        self.pcm16LE = pcm16LE
        self.sampleRate = sampleRate
        self.channels = channels
        self.hostTimeNs = hostTimeNs
        self.rmsDbfs = rmsDbfs
        self.seq = seq
    }
}

/// Serial-queue stateful audio converter and fixed-chunk framer.
///
/// Reuses `AVAudioConverter`, input copy buffer, converted output scratch buffer, and pending sample
/// storage across calls so the steady-state audio callback path performs zero converter or scratch
/// buffer reallocations.
public final class SystemAudioConverter {
    public let outputFormat: SystemAudioFormat

    private let targetAudioFormat: AVAudioFormat
    private var converter: AVAudioConverter?
    private var cachedSourceFormat: AVAudioFormat?
    private var scratchInputBuffer: AVAudioPCMBuffer?
    private var scratchOutputBuffer: AVAudioPCMBuffer?
    private var scratchDownmixBuffer: AVAudioPCMBuffer?
    private var pendingSamples: [Int16] = []
    private var pendingReadIndex: Int = 0
    private var seq: UInt32 = 0

    /// Diagnostic counters for verifying zero-allocation reuse in steady state.
    public private(set) var converterBuildCount: Int = 0
    public private(set) var scratchBufferAllocationCount: Int = 0

    public init(outputFormat: SystemAudioFormat = .sttMono16k) {
        self.outputFormat = outputFormat
        guard let target = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: outputFormat.sampleRate,
            channels: AVAudioChannelCount(outputFormat.channels),
            interleaved: true
        ) else {
            preconditionFailure("Unable to create target AVAudioFormat for \(outputFormat)")
        }
        self.targetAudioFormat = target
        self.pendingSamples.reserveCapacity(max(outputFormat.samplesPerChunk * 4, 4096))
    }

    /// Extracts PCM from a ScreenCaptureKit `CMSampleBuffer` (`SCStreamOutputType.audio`), converts
    /// to target Int16 LE format, and emits fixed-size chunks.
    public func process(_ sampleBuffer: CMSampleBuffer, hostTimeNs: UInt64) -> [SystemAudioChunk] {
        guard CMSampleBufferDataIsReady(sampleBuffer),
              let description = CMSampleBufferGetFormatDescription(sampleBuffer),
              let basicDescription = CMAudioFormatDescriptionGetStreamBasicDescription(description) else {
            return []
        }

        let frames = AVAudioFrameCount(CMSampleBufferGetNumSamples(sampleBuffer))
        guard frames > 0 else { return [] }

        var sourceDescription = basicDescription.pointee
        guard let sourceFormat = AVAudioFormat(streamDescription: &sourceDescription) else {
            return []
        }

        guard let inputBuffer = reusableInputBuffer(for: sourceFormat, frameCount: frames) else {
            return []
        }
        inputBuffer.frameLength = frames

        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(
            sampleBuffer,
            at: 0,
            frameCount: Int32(frames),
            into: inputBuffer.mutableAudioBufferList
        ) == noErr else {
            return []
        }

        return processBuffer(inputBuffer, hostTimeNs: hostTimeNs)
    }

    /// Pure testable entry point accepting an `AVAudioPCMBuffer` directly (no ScreenCaptureKit required).
    public func processBuffer(_ source: AVAudioPCMBuffer, hostTimeNs: UInt64) -> [SystemAudioChunk] {
        let frames = source.frameLength
        guard frames > 0 else { return [] }

        // ScreenCaptureKit delivers 48 kHz non-interleaved Float32 stereo. When converting stereo (or
        // multi-channel) Float32 to mono, average channels explicitly into a reused mono Float32
        // scratch buffer before resampling so left and right channels always contribute equally
        // with unity gain for correlated signals (preserving exact analytical RMS).
        let effectiveSource: AVAudioPCMBuffer
        if outputFormat.channels == 1,
           source.format.channelCount > 1,
           source.format.commonFormat == .pcmFormatFloat32,
           let downmixed = downmixFloat32ToMono(source) {
            effectiveSource = downmixed
        } else {
            effectiveSource = source
        }

        guard let converter = ensureConverter(for: effectiveSource.format) else {
            return []
        }

        let ratio = targetAudioFormat.sampleRate / effectiveSource.format.sampleRate
        let expectedFrames = AVAudioFrameCount((Double(frames) * ratio).rounded(.up)) + 16
        guard let outputBuffer = reusableOutputBuffer(minFrames: expectedFrames) else {
            return []
        }
        outputBuffer.frameLength = outputBuffer.frameCapacity

        var supplied = false
        var conversionError: NSError?
        let status = converter.convert(to: outputBuffer, error: &conversionError) { _, inputStatus in
            guard !supplied else {
                inputStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            inputStatus.pointee = .haveData
            return effectiveSource
        }

        guard conversionError == nil, status != .error, outputBuffer.frameLength > 0 else {
            return []
        }

        let convertedSampleCount = Int(outputBuffer.frameLength) * Int(outputFormat.channels)
        let buffers = UnsafeMutableAudioBufferListPointer(outputBuffer.mutableAudioBufferList)
        guard let audioBuffer = buffers.first,
              let rawBytes = audioBuffer.mData,
              audioBuffer.mDataByteSize > 0 else {
            return []
        }

        let availableSamples = min(
            convertedSampleCount,
            Int(audioBuffer.mDataByteSize) / MemoryLayout<Int16>.size
        )
        guard availableSamples > 0 else { return [] }

        let typedPtr = rawBytes.bindMemory(to: Int16.self, capacity: availableSamples)
        appendPendingSamples(UnsafeBufferPointer(start: typedPtr, count: availableSamples))

        return drainFullChunks(baseHostTimeNs: hostTimeNs)
    }

    /// Drains any remaining samples held inside `AVAudioConverter`'s resampler filter (by signalling
    /// `.endOfStream`) and emits all remaining full chunks plus any trailing partial chunk.
    public func drain(hostTimeNs: UInt64) -> [SystemAudioChunk] {
        drainConverterFilter()
        var chunks = drainFullChunks(baseHostTimeNs: hostTimeNs)
        let remaining = pendingSamples.count - pendingReadIndex
        if remaining > 0 {
            let chunkDurationNs = UInt64(outputFormat.chunkDurationMs) * 1_000_000
            let ts = hostTimeNs &+ UInt64(chunks.count) &* chunkDurationNs
            chunks.append(makeChunk(range: pendingReadIndex..<pendingSamples.count, hostTimeNs: ts))
            pendingSamples.removeAll(keepingCapacity: true)
            pendingReadIndex = 0
        }
        converter?.reset()
        return chunks
    }

    /// Drains `AVAudioConverter` (`.endOfStream`) and flushes any remaining buffered samples into a
    /// single trailing chunk, returning `nil` if no buffered or filter-primed samples remain.
    public func flush(hostTimeNs: UInt64) -> SystemAudioChunk? {
        drainConverterFilter()
        let remaining = pendingSamples.count - pendingReadIndex
        guard remaining > 0 else {
            converter?.reset()
            return nil
        }
        let chunk = makeChunk(
            range: pendingReadIndex..<pendingSamples.count,
            hostTimeNs: hostTimeNs
        )
        pendingSamples.removeAll(keepingCapacity: true)
        pendingReadIndex = 0
        converter?.reset()
        return chunk
    }

    /// Resets converter filter state, pending samples, and sequence counter without releasing capacity.
    public func reset() {
        converter?.reset()
        pendingSamples.removeAll(keepingCapacity: true)
        pendingReadIndex = 0
        seq = 0
    }

    /// Computes RMS level in dBFS for signed 16-bit PCM samples, floored at `-120.0` dBFS.
    public static func rmsDbfs(_ samples: [Int16]) -> Double {
        samples.withUnsafeBufferPointer { rmsDbfs($0) }
    }

    internal static func rmsDbfs(_ samples: UnsafeBufferPointer<Int16>) -> Double {
        guard !samples.isEmpty else { return -120.0 }
        var sumSquares: Double = 0.0
        for sample in samples {
            let value = Double(sample)
            sumSquares += value * value
        }
        let meanSquare = sumSquares / Double(samples.count)
        guard meanSquare > 0.0 else { return -120.0 }
        let rms = sqrt(meanSquare) / 32768.0
        guard rms > 0.0 else { return -120.0 }
        return max(-120.0, 20.0 * log10(rms))
    }

    // MARK: - Private Reusable Buffers

    /// Feeds `.endOfStream` into the cached `AVAudioConverter` until its internal resampler filter
    /// is completely drained, appending any recovered trailing Int16 samples into `pendingSamples`.
    private func drainConverterFilter() {
        guard let converter else { return }
        let drainFrames = AVAudioFrameCount(max(outputFormat.framesPerChunk, 256))
        for _ in 0..<16 {
            guard let outputBuffer = reusableOutputBuffer(minFrames: drainFrames) else { break }
            outputBuffer.frameLength = outputBuffer.frameCapacity
            var conversionError: NSError?
            let status = converter.convert(to: outputBuffer, error: &conversionError) { _, inputStatus in
                inputStatus.pointee = .endOfStream
                return nil
            }
            guard conversionError == nil, status != .error else { break }
            if outputBuffer.frameLength > 0 {
                let convertedSampleCount = Int(outputBuffer.frameLength) * Int(outputFormat.channels)
                let buffers = UnsafeMutableAudioBufferListPointer(outputBuffer.mutableAudioBufferList)
                if let audioBuffer = buffers.first,
                   let rawBytes = audioBuffer.mData,
                   audioBuffer.mDataByteSize > 0 {
                    let availableSamples = min(
                        convertedSampleCount,
                        Int(audioBuffer.mDataByteSize) / MemoryLayout<Int16>.size
                    )
                    if availableSamples > 0 {
                        let typedPtr = rawBytes.bindMemory(to: Int16.self, capacity: availableSamples)
                        appendPendingSamples(UnsafeBufferPointer(start: typedPtr, count: availableSamples))
                    }
                }
            }
            if status == .endOfStream || outputBuffer.frameLength == 0 {
                break
            }
        }
    }

    private func ensureConverter(for sourceFormat: AVAudioFormat) -> AVAudioConverter? {
        if let converter, let cached = cachedSourceFormat, cached.isEqual(sourceFormat) {
            return converter
        }
        guard let built = AVAudioConverter(from: sourceFormat, to: targetAudioFormat) else {
            return nil
        }
        if sourceFormat.channelCount > targetAudioFormat.channelCount {
            built.downmix = true
        }
        self.converter = built
        self.cachedSourceFormat = sourceFormat
        self.converterBuildCount += 1
        return built
    }

    private func reusableInputBuffer(for format: AVAudioFormat, frameCount: AVAudioFrameCount) -> AVAudioPCMBuffer? {
        if let existing = scratchInputBuffer,
           existing.format.isEqual(format),
           existing.frameCapacity >= frameCount {
            return existing
        }
        let capacity = max(frameCount, 4096)
        guard let created = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else {
            return nil
        }
        scratchInputBuffer = created
        scratchBufferAllocationCount += 1
        return created
    }

    private func reusableOutputBuffer(minFrames: AVAudioFrameCount) -> AVAudioPCMBuffer? {
        if let existing = scratchOutputBuffer, existing.frameCapacity >= minFrames {
            return existing
        }
        let capacity = max(minFrames, AVAudioFrameCount(outputFormat.framesPerChunk * 4), 2048)
        guard let created = AVAudioPCMBuffer(pcmFormat: targetAudioFormat, frameCapacity: capacity) else {
            return nil
        }
        scratchOutputBuffer = created
        scratchBufferAllocationCount += 1
        return created
    }

    private func downmixFloat32ToMono(_ source: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        let frames = Int(source.frameLength)
        let channelCount = Int(source.format.channelCount)
        guard frames > 0, channelCount > 1 else { return nil }

        let monoFormat: AVAudioFormat
        if let existing = scratchDownmixBuffer,
           existing.format.sampleRate == source.format.sampleRate,
           existing.frameCapacity >= source.frameLength {
            monoFormat = existing.format
        } else {
            guard let createdFormat = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: source.format.sampleRate,
                channels: 1,
                interleaved: false
            ) else {
                return nil
            }
            monoFormat = createdFormat
            let capacity = max(source.frameLength, 4096)
            guard let createdBuffer = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: capacity) else {
                return nil
            }
            scratchDownmixBuffer = createdBuffer
            scratchBufferAllocationCount += 1
        }

        guard let destination = scratchDownmixBuffer,
              let destData = destination.floatChannelData?[0] else {
            return nil
        }
        destination.frameLength = source.frameLength

        let scale = 1.0 / Float(channelCount)
        if source.format.isInterleaved {
            let buffers = UnsafeMutableAudioBufferListPointer(source.mutableAudioBufferList)
            guard let raw = buffers.first?.mData else { return nil }
            let interleaved = raw.assumingMemoryBound(to: Float.self)
            for frame in 0..<frames {
                let base = frame * channelCount
                var sum: Float = 0
                for ch in 0..<channelCount {
                    sum += interleaved[base + ch]
                }
                destData[frame] = sum * scale
            }
        } else {
            guard let channels = source.floatChannelData else { return nil }
            if channelCount == 2 {
                let left = channels[0]
                let right = channels[1]
                for frame in 0..<frames {
                    destData[frame] = (left[frame] + right[frame]) * 0.5
                }
            } else {
                for frame in 0..<frames {
                    var sum: Float = 0
                    for ch in 0..<channelCount {
                        sum += channels[ch][frame]
                    }
                    destData[frame] = sum * scale
                }
            }
        }
        return destination
    }

    private func appendPendingSamples(_ samples: UnsafeBufferPointer<Int16>) {
        // Compact consumed prefix before appending so pendingSamples stays bounded without reallocating.
        if pendingReadIndex > 0 {
            let unread = pendingSamples.count - pendingReadIndex
            if unread == 0 {
                pendingSamples.removeAll(keepingCapacity: true)
                pendingReadIndex = 0
            } else if pendingReadIndex >= outputFormat.samplesPerChunk * 2 {
                pendingSamples.withUnsafeMutableBufferPointer { buf in
                    guard let base = buf.baseAddress else { return }
                    base.update(from: base.advanced(by: pendingReadIndex), count: unread)
                }
                pendingSamples.removeLast(pendingReadIndex)
                pendingReadIndex = 0
            }
        }
        pendingSamples.append(contentsOf: samples)
    }

    private func drainFullChunks(baseHostTimeNs: UInt64) -> [SystemAudioChunk] {
        let samplesPerChunk = outputFormat.samplesPerChunk
        let available = pendingSamples.count - pendingReadIndex
        let chunkCount = available / samplesPerChunk
        guard chunkCount > 0 else { return [] }

        var chunks: [SystemAudioChunk] = []
        chunks.reserveCapacity(chunkCount)
        let chunkDurationNs = UInt64(outputFormat.chunkDurationMs) * 1_000_000

        for index in 0..<chunkCount {
            let start = pendingReadIndex
            let end = start + samplesPerChunk
            let ts = baseHostTimeNs &+ UInt64(index) &* chunkDurationNs
            chunks.append(makeChunk(range: start..<end, hostTimeNs: ts))
            pendingReadIndex = end
        }

        if pendingReadIndex == pendingSamples.count {
            pendingSamples.removeAll(keepingCapacity: true)
            pendingReadIndex = 0
        }
        return chunks
    }

    private func makeChunk(range: Range<Int>, hostTimeNs: UInt64) -> SystemAudioChunk {
        let count = range.count
        var data = Data(count: count * MemoryLayout<Int16>.size)
        var rms: Double = -120.0

        pendingSamples.withUnsafeBufferPointer { srcBuf in
            guard let srcBase = srcBuf.baseAddress else { return }
            let slicePtr = UnsafeBufferPointer(start: srcBase.advanced(by: range.lowerBound), count: count)
            rms = Self.rmsDbfs(slicePtr)

            data.withUnsafeMutableBytes { dstRaw in
                let dst = dstRaw.bindMemory(to: Int16.self)
                for i in 0..<count {
                    dst[i] = slicePtr[i].littleEndian
                }
            }
        }

        let currentSeq = seq
        seq &+= 1
        return SystemAudioChunk(
            pcm16LE: data,
            sampleRate: Int(outputFormat.sampleRate),
            channels: Int(outputFormat.channels),
            hostTimeNs: hostTimeNs,
            rmsDbfs: rms,
            seq: currentSeq
        )
    }
}
