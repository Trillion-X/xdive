// Run with test-decoder-limit.sh. No capture or peer connection.
private func makeTestBuffer(width: Int, height: Int, seed: UInt8) -> CVPixelBuffer {
    var pixels: CVPixelBuffer?
    precondition(CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &pixels) == kCVReturnSuccess)
    let buf = pixels!
    CVPixelBufferLockBaseAddress(buf, [])
    if let base = CVPixelBufferGetBaseAddress(buf) {
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buf)
        let ptr = base.assumingMemoryBound(to: UInt8.self)
        for y in 0..<height {
            memset(ptr + y * bytesPerRow, Int32((y &+ Int(seed) &* 31) & 0xFF), width * 4)
        }
    }
    CVPixelBufferUnlockBaseAddress(buf, [])
    SharedVideoEncoder.mark(buf, screen: "dec-test")
    return buf
}

private func cloneImage(_ src: RTCEncodedImage) -> RTCEncodedImage {
    let copy = RTCEncodedImage()
    copy.buffer = src.buffer
    copy.encodedWidth = src.encodedWidth
    copy.encodedHeight = src.encodedHeight
    copy.timeStamp = src.timeStamp
    copy.captureTimeMs = src.captureTimeMs
    copy.frameType = src.frameType
    copy.rotation = src.rotation
    copy.qp = src.qp
    copy.contentType = src.contentType
    return copy
}

private func encodeHEVCStream(count: Int, keyIndices: Set<Int>) -> [RTCEncodedImage] {
    let shared = SharedVideoEncoder()
    let seat = SharedVideoEncoder.Seat(shared, .hevc, pace: 60)
    let settings = RTCVideoEncoderSettings()
    settings.width = 3840
    settings.height = 2160
    settings.startBitrate = 40000
    let lock = NSLock()
    var images: [RTCEncodedImage] = []
    let got = DispatchSemaphore(value: 0)
    seat.setCallback { image, _ in
        lock.withLock { images.append(cloneImage(image)) }
        got.signal()
        return true
    }
    _ = seat.startEncode(with: settings, numberOfCores: 1)
    let pool = (0..<4).map { makeTestBuffer(width: 3840, height: 2160, seed: UInt8($0 * 53 + 7)) }
    for i in 0..<count {
        let buf = pool[i % pool.count]
        // Space keyframes by >= 600ms so SharedVideoEncoder's 500ms keyEvery allows the recovery keyframe.
        let ms = Int64(1000 + i * 50)
        let frame = RTCVideoFrame(buffer: RTCCVPixelBuffer(pixelBuffer: buf), rotation: ._0, timeStampNs: ms * 1_000_000)
        let types: [NSNumber] = keyIndices.contains(i) ? [NSNumber(value: RTCFrameType.videoFrameKey.rawValue)] : []
        precondition(seat.encode(frame, codecSpecificInfo: nil, frameTypes: types) == 0)
        guard got.wait(timeout: .now() + 10) == .success else { fatalError("HEVC encode timed out at \(i)") }
    }
    _ = seat.release()
    return images
}

@main
struct DecoderLimitTest {
    static func main() {
        let burstCount = 32
        let postBurstDelta = burstCount
        let recoveryKeyIndex = burstCount + 1
        let recoveryDeltaIndex = burstCount + 2
        let total = burstCount + 3
        let stream = encodeHEVCStream(count: total, keyIndices: [0, recoveryKeyIndex])
        precondition(stream.count == total)
        precondition(stream[0].frameType == .videoFrameKey)
        precondition(stream[recoveryKeyIndex].frameType == .videoFrameKey)
        precondition(stream[recoveryDeltaIndex].frameType == .videoFrameDelta)

        let decoder = HEVCDecoder()
        _ = decoder.startDecode(withNumberOfCores: 1)
        let lock = NSLock()
        var inFlight = 0
        var peakInFlight = 0
        var deliveredCount = 0
        let recoveredKeySem = DispatchSemaphore(value: 0)
        let recoveredDeltaSem = DispatchSemaphore(value: 0)

        decoder.setCallback { frame in
            let ms = frame.timeStampNs / 1_000_000
            lock.withLock {
                inFlight -= 1
                deliveredCount += 1
            }
            if ms == stream[recoveryKeyIndex].captureTimeMs { recoveredKeySem.signal() }
            if ms == stream[recoveryDeltaIndex].captureTimeMs { recoveredDeltaSem.signal() }
        }

        // Submit a burst of 4K HEVC frames back-to-back without waiting for decode completion.
        var accepted = 0
        var rejected = 0
        for i in 0..<burstCount {
            let ret = decoder.decode(stream[i], missingFrames: false, codecSpecificInfo: nil, renderTimeMs: 0)
            if ret == 0 {
                accepted += 1
                lock.withLock {
                    inFlight += 1
                    peakInFlight = max(peakInFlight, inFlight)
                }
            } else {
                rejected += 1
            }
        }

        // Wait for all accepted burst frames to finish decoding.
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if lock.withLock({ inFlight == 0 }) { break }
            Thread.sleep(forTimeInterval: 0.01)
        }
        // Let the final output handler's defer finish updating decoder state.
        Thread.sleep(forTimeInterval: 0.02)
        let inFlightAfterBurst = lock.withLock { inFlight }

        // After hitting the limit, a delta must be rejected (non-zero -> WebRTC asks for a key picture).
        let deltaAfterLimitRet = decoder.decode(stream[postBurstDelta], missingFrames: false, codecSpecificInfo: nil, renderTimeMs: 0)
        // A keyframe must be accepted and decoded.
        let keyRet = decoder.decode(stream[recoveryKeyIndex], missingFrames: false, codecSpecificInfo: nil, renderTimeMs: 0)
        if keyRet == 0 { lock.withLock { inFlight += 1 } }
        let recoveredKey = recoveredKeySem.wait(timeout: .now() + 5) == .success

        // A delta after the keyframe must be accepted and decoded too (decoding never stands still).
        let deltaAfterKeyRet = decoder.decode(stream[recoveryDeltaIndex], missingFrames: false, codecSpecificInfo: nil, renderTimeMs: 0)
        if deltaAfterKeyRet == 0 { lock.withLock { inFlight += 1 } }
        let recoveredDelta = recoveredDeltaSem.wait(timeout: .now() + 5) == .success

        _ = decoder.release()
        let delivered = lock.withLock { deliveredCount }
        print("decoder-limit: peakInFlight=\(peakInFlight) accepted=\(accepted) rejected=\(rejected) inFlightAfterBurst=\(inFlightAfterBurst) deltaAfterLimitRet=\(deltaAfterLimitRet) keyRet=\(keyRet) recoveredKey=\(recoveredKey) deltaAfterKeyRet=\(deltaAfterKeyRet) recoveredDelta=\(recoveredDelta) delivered=\(delivered)")

        let ok = peakInFlight <= 4
            && rejected > 0
            && inFlightAfterBurst == 0
            && deltaAfterLimitRet != 0
            && keyRet == 0 && recoveredKey
            && deltaAfterKeyRet == 0 && recoveredDelta
        exit(ok ? 0 : 1)
    }
}
