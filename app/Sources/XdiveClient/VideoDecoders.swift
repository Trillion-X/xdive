import CoreVideo
import Foundation
import VideoToolbox
@preconcurrency import WebRTC

/// WebRTC's own decoders, and one it doesn't have: H.265, which the Mac's video chip reads.
public final class VideoDecoders: NSObject, RTCVideoDecoderFactory, @unchecked Sendable {
    private let others = RTCDefaultVideoDecoderFactory()

    public func supportedCodecs() -> [RTCVideoCodecInfo] { [SharedVideoEncoder.Codec.hevc.info] + others.supportedCodecs() }

    public func createDecoder(_ info: RTCVideoCodecInfo) -> (any RTCVideoDecoder)? {
        info.name == SharedVideoEncoder.Codec.hevc.rawValue ? HEVCDecoder() : others.createDecoder(info)
    }
}

/// WebRTC calls it from one thread at a time.
private final class HEVCDecoder: NSObject, RTCVideoDecoder, @unchecked Sendable {
    private static let mostInWork = 4

    /// Decode backpressure and recovery bookkeeping; `lock` is never held across callbacks or VideoToolbox calls.
    fileprivate final class Gate: @unchecked Sendable {
        final class Ticket: @unchecked Sendable {
            fileprivate let generation: UInt64
            fileprivate let keyframeNumber: UInt64
            fileprivate var active = true
            fileprivate init(generation: UInt64, keyframeNumber: UInt64) {
                self.generation = generation
                self.keyframeNumber = keyframeNumber
            }
        }

        private let limit: Int
        fileprivate let lock = NSLock()
        fileprivate var isBroken = false
        fileprivate var inWork = 0
        private var generation: UInt64 = 0
        private var keyframeNumber: UInt64 = 0

        init(limit: Int = HEVCDecoder.mostInWork) { self.limit = limit }

        func canAccept(isKey: Bool) -> Bool {
            lock.withLock {
                if inWork >= limit {
                    isBroken = true
                    return false
                }
                return !isBroken || isKey
            }
        }

        func begin(isKey: Bool) -> Ticket {
            lock.withLock {
                inWork += 1
                if isKey {
                    isBroken = false
                    keyframeNumber &+= 1
                }
                return Ticket(generation: generation, keyframeNumber: keyframeNumber)
            }
        }

        func finish(_ ticket: Ticket, failed: Bool) {
            lock.withLock {
                guard ticket.active else { return }
                ticket.active = false
                guard generation == ticket.generation else { return }
                if inWork > 0 { inWork -= 1 }
                if failed, keyframeNumber == ticket.keyframeNumber { isBroken = true }
            }
        }

        func endSession() {
            lock.withLock {
                generation &+= 1
                inWork = 0
            }
        }

        func reset() {
            lock.withLock { isBroken = false }
        }
    }

    /// Held while a picture is handed over, so none comes after `release`.
    private let handing = NSLock()
    private var callback: RTCVideoDecoderCallback?
    fileprivate let gate = Gate()
    private var session: VTDecompressionSession?
    private var format: CMVideoFormatDescription?
    /// What a decoder has to know before the first picture, as it came.
    private var known: [Data] = []

    func setCallback(_ callback: @escaping RTCVideoDecoderCallback) { handing.withLock { self.callback = callback } }
    func startDecode(withNumberOfCores numberOfCores: Int32) -> Int { 0 }
    func implementationName() -> String { "VideoToolbox" }

    func release() -> Int {
        handing.withLock { callback = nil }
        end()
        gate.reset()
        known = []
        return 0
    }

    private func end() {
        guard let session else { return }
        VTDecompressionSessionWaitForAsynchronousFrames(session)
        VTDecompressionSessionInvalidate(session)
        gate.endSession()
        (self.session, format) = (nil, nil)
    }

    /// Not 0: WebRTC asks for a key picture.
    func decode(_ image: RTCEncodedImage, missingFrames: Bool, codecSpecificInfo info: (any RTCCodecSpecificInfo)?, renderTimeMs: Int64) -> Int {
        let isKey = image.frameType == .videoFrameKey
        guard gate.canAccept(isKey: isKey) else { return -1 }
        let parts = Self.parts(of: image.buffer), news = parts.filter { (32...34).contains(Self.kind($0)) }
        if !news.isEmpty, news != known {
            end()
            known = news
        }
        if session == nil, !start() { return -1 }
        guard let session, let format, let sample = Self.sample(parts.filter { !(32...34).contains(Self.kind($0)) }, format) else { return -1 }
        let (stamp, at, rotation) = (Int32(bitPattern: image.timeStamp), image.captureTimeMs * 1_000_000, image.rotation)
        let ticket = gate.begin(isKey: isKey)
        let error = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [._EnableAsynchronousDecompression, ._1xRealTimePlayback], infoFlagsOut: nil) { [weak self] error, _, picture, _, _ in
            guard let self else { return }
            var failed = false
            defer { self.gate.finish(ticket, failed: failed) }
            self.handing.withLock {
                guard error == noErr, let picture else { failed = true; return }
                let frame = RTCVideoFrame(buffer: RTCCVPixelBuffer(pixelBuffer: picture), rotation: rotation, timeStampNs: at)
                frame.timeStamp = stamp
                self.callback?(frame)
            }
        }
        if error != noErr {
            gate.finish(ticket, failed: true)
            return -1
        }
        return 0
    }

    private func start() -> Bool {
        guard known.count >= 3 else { return false }
        let sizes = known.map(\.count), all = known.map { $0 as NSData }
        let error = all.map { $0.bytes.assumingMemoryBound(to: UInt8.self) }.withUnsafeBufferPointer { parts in
            CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: nil, parameterSetCount: sizes.count, parameterSetPointers: parts.baseAddress!, parameterSetSizes: sizes,
                                                                nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &format)
        }
        withExtendedLifetime(all) {}
        guard error == noErr, let format else { return false }
        let what: [CFString: Any] = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelBufferIOSurfacePropertiesKey: [:],
                                     kCVPixelBufferMetalCompatibilityKey: true]
        guard VTDecompressionSessionCreate(allocator: nil, formatDescription: format, decoderSpecification: nil, imageBufferAttributes: what as CFDictionary,
                                           outputCallback: nil, decompressionSessionOut: &session) == noErr, let session else { return false }
        VTSessionSetProperty(session, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        return true
    }

    private static func kind(_ part: Data) -> Int { part.first.map { Int($0 >> 1 & 0x3F) } ?? -1 }

    /// The parts between the marks (0 0 1, mostly with one more 0 before it).
    static func parts(of data: Data) -> [Data] {
        var marks: [(at: Int, after: Int)] = []
        data.withUnsafeBytes { (all: UnsafeRawBufferPointer) in
            let bytes = all.bindMemory(to: UInt8.self)
            var i = 0
            while i + 2 < bytes.count {
                if bytes[i + 2] > 1 { i += 3 } else if bytes[i] == 0, bytes[i + 1] == 0, bytes[i + 2] == 1 {
                    marks.append((i > 0 && bytes[i - 1] == 0 ? i - 1 : i, i + 3))
                    i += 3
                } else { i += 1 }
            }
        }
        return marks.indices.compactMap { i in
            let end = i + 1 < marks.count ? marks[i + 1].at : data.count
            return marks[i].after < end ? data.subdata(in: data.startIndex + marks[i].after..<data.startIndex + end) : nil
        }
    }

    /// As the chip wants it: how long each part is, then the part.
    private static func sample(_ parts: [Data], _ format: CMVideoFormatDescription) -> CMSampleBuffer? {
        guard !parts.isEmpty else { return nil }
        let length = parts.reduce(0) { $0 + 4 + $1.count }
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: length, blockAllocator: nil, customBlockSource: nil, offsetToData: 0,
                                                 dataLength: length, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr, let block else { return nil }
        var at = 0
        for part in parts {
            withUnsafeBytes(of: UInt32(part.count).bigEndian) { _ = CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: at, dataLength: 4) }
            part.withUnsafeBytes { _ = CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: at + 4, dataLength: part.count) }
            at += 4 + part.count
        }
        var sample: CMSampleBuffer?, size = length
        guard CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 0, sampleTimingArray: nil,
                                        sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample) == noErr else { return nil }
        return sample
    }
}
