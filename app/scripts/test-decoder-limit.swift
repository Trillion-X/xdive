// Run with test-decoder-limit.sh. No capture or peer connection.
private extension HEVCDecoder {
    var currentInWork: Int { gate.lock.withLock { gate.inWork } }
}

private extension HEVCDecoder.Gate {
    var snapshot: (inWork: Int, isBroken: Bool) { lock.withLock { (inWork, isBroken) } }
}

private final class FlightCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var inFlight = 0
    private var peak = 0
    private var delivered = 0

    func submitted() {
        lock.withLock {
            inFlight += 1
            peak = max(peak, inFlight)
        }
    }

    func completed() {
        lock.withLock {
            inFlight -= 1
            delivered += 1
        }
    }

    var snapshot: (inFlight: Int, peak: Int, delivered: Int) {
        lock.withLock { (inFlight, peak, delivered) }
    }
}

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

private func cloneImage(_ src: RTCEncodedImage, buffer: Data? = nil) -> RTCEncodedImage {
    let copy = RTCEncodedImage()
    copy.buffer = buffer ?? src.buffer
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

private func corruptSliceTail(of data: Data) -> Data {
    let parts = HEVCDecoder.parts(of: data)
    var out = Data()
    for part in parts {
        out.append(contentsOf: [0, 0, 0, 1])
        let kind = part.first.map { Int($0 >> 1 & 0x3F) } ?? -1
        if (32...34).contains(kind) {
            out.append(part)
        } else {
            var bad = part
            if bad.count > 40 {
                for i in (bad.count / 2)..<bad.count { bad[i] ^= 0xAA }
            }
            out.append(bad)
        }
    }
    return out
}

private func encodeHEVCStream(width: UInt16 = 3840, height: UInt16 = 2160, bitrate: UInt32 = 40000, times: [Int64], keyIndices: Set<Int>) -> [RTCEncodedImage] {
    let shared = SharedVideoEncoder()
    let seat = SharedVideoEncoder.Seat(shared, .hevc, pace: 60)
    let settings = RTCVideoEncoderSettings()
    settings.width = width
    settings.height = height
    settings.startBitrate = bitrate
    let lock = NSLock()
    var images: [RTCEncodedImage] = []
    let got = DispatchSemaphore(value: 0)
    seat.setCallback { image, _ in
        lock.withLock { images.append(cloneImage(image)) }
        got.signal()
        return true
    }
    _ = seat.startEncode(with: settings, numberOfCores: 1)
    let pool = (0..<4).map { makeTestBuffer(width: Int(width), height: Int(height), seed: UInt8($0 * 53 + 7)) }
    for i in 0..<times.count {
        let buf = pool[i % pool.count]
        let frame = RTCVideoFrame(buffer: RTCCVPixelBuffer(pixelBuffer: buf), rotation: ._0, timeStampNs: times[i] * 1_000_000)
        let types: [NSNumber] = keyIndices.contains(i) ? [NSNumber(value: RTCFrameType.videoFrameKey.rawValue)] : []
        precondition(seat.encode(frame, codecSpecificInfo: nil, frameTypes: types) == 0)
        guard got.wait(timeout: .now() + 10) == .success else { fatalError("HEVC encode timed out at \(i)") }
    }
    _ = seat.release()
    return images
}

private func waitForInWorkZero(_ decoder: HEVCDecoder, timeout: TimeInterval = 5) -> Int {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if decoder.currentInWork == 0 { return 0 }
        Thread.sleep(forTimeInterval: 0.01)
    }
    return decoder.currentInWork
}

@main
struct DecoderLimitTest {
    static func testBurstLimit() -> Bool {
        let burstCount = 32
        let postBurstDelta = burstCount
        let recoveryKeyIndex = burstCount + 1
        let recoveryDeltaIndex = burstCount + 2
        let total = burstCount + 3
        // Space keyframes by >= 600ms so SharedVideoEncoder's 500ms keyEvery allows the recovery keyframe.
        let times = (0..<total).map { Int64(1000 + $0 * 50) }
        let stream = encodeHEVCStream(times: times, keyIndices: [0, recoveryKeyIndex])
        precondition(stream.count == total)
        precondition(stream[0].frameType == .videoFrameKey)
        precondition(stream[recoveryKeyIndex].frameType == .videoFrameKey)
        precondition(stream[recoveryDeltaIndex].frameType == .videoFrameDelta)

        let decoder = HEVCDecoder()
        _ = decoder.startDecode(withNumberOfCores: 1)
        let flight = FlightCounter()
        let recoveredKeySem = DispatchSemaphore(value: 0)
        let recoveredDeltaSem = DispatchSemaphore(value: 0)

        decoder.setCallback { frame in
            let ms = frame.timeStampNs / 1_000_000
            flight.completed()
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
                flight.submitted()
            } else {
                rejected += 1
            }
        }

        // Wait for all accepted burst frames to finish decoding.
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if flight.snapshot.inFlight == 0 && decoder.currentInWork == 0 { break }
            Thread.sleep(forTimeInterval: 0.01)
        }
        let inFlightAfterBurst = flight.snapshot.inFlight

        // After hitting the limit, a delta must be rejected (non-zero -> WebRTC asks for a key picture).
        let deltaAfterLimitRet = decoder.decode(stream[postBurstDelta], missingFrames: false, codecSpecificInfo: nil, renderTimeMs: 0)
        // A keyframe must be accepted and decoded.
        let keyRet = decoder.decode(stream[recoveryKeyIndex], missingFrames: false, codecSpecificInfo: nil, renderTimeMs: 0)
        if keyRet == 0 { flight.submitted() }
        let recoveredKey = recoveredKeySem.wait(timeout: .now() + 5) == .success

        // A delta after the keyframe must be accepted and decoded too (decoding never stands still).
        let deltaAfterKeyRet = decoder.decode(stream[recoveryDeltaIndex], missingFrames: false, codecSpecificInfo: nil, renderTimeMs: 0)
        if deltaAfterKeyRet == 0 { flight.submitted() }
        let recoveredDelta = recoveredDeltaSem.wait(timeout: .now() + 5) == .success

        let inWorkEnd = waitForInWorkZero(decoder)
        _ = decoder.release()
        let snap = flight.snapshot
        print("decoder-limit: peakInFlight=\(snap.peak) accepted=\(accepted) rejected=\(rejected) inFlightAfterBurst=\(inFlightAfterBurst) deltaAfterLimitRet=\(deltaAfterLimitRet) keyRet=\(keyRet) recoveredKey=\(recoveredKey) deltaAfterKeyRet=\(deltaAfterKeyRet) recoveredDelta=\(recoveredDelta) delivered=\(snap.delivered) inWorkEnd=\(inWorkEnd)")

        return snap.peak <= 4
            && rejected > 0
            && inFlightAfterBurst == 0
            && deltaAfterLimitRet != 0
            && keyRet == 0 && recoveredKey
            && deltaAfterKeyRet == 0 && recoveredDelta
            && inWorkEnd == 0
    }

    static func testRecoveryCases() -> Bool {
        // 0: K0, 1: D1, 2: K1, 3: D2, 4: K2, 5: D3
        let stream = encodeHEVCStream(width: 1920, height: 1080, bitrate: 10000,
                                      times: [1000, 1050, 1700, 1750, 2400, 2450], keyIndices: [0, 2, 4])
        precondition(stream[0].frameType == .videoFrameKey && stream[1].frameType == .videoFrameDelta)
        precondition(stream[2].frameType == .videoFrameKey && stream[3].frameType == .videoFrameDelta)
        precondition(stream[4].frameType == .videoFrameKey && stream[5].frameType == .videoFrameDelta)

        // Case 1: older corrupted delta fails asynchronously after a recovery keyframe is handed in;
        // following deltas must still be accepted and decoded.
        let dec1 = HEVCDecoder()
        _ = dec1.startDecode(withNumberOfCores: 1)
        let k0Sem1 = DispatchSemaphore(value: 0)
        let k1Sem1 = DispatchSemaphore(value: 0)
        let d2Sem1 = DispatchSemaphore(value: 0)
        dec1.setCallback { frame in
            let ms = frame.timeStampNs / 1_000_000
            if ms == stream[0].captureTimeMs { k0Sem1.signal() }
            if ms == stream[2].captureTimeMs { k1Sem1.signal() }
            if ms == stream[3].captureTimeMs { d2Sem1.signal() }
        }
        precondition(dec1.decode(stream[0], missingFrames: false, codecSpecificInfo: nil, renderTimeMs: 0) == 0)
        precondition(k0Sem1.wait(timeout: .now() + 5) == .success)
        _ = waitForInWorkZero(dec1)

        let badDelta = cloneImage(stream[1], buffer: corruptSliceTail(of: stream[1].buffer))
        let badDeltaRet = dec1.decode(badDelta, missingFrames: false, codecSpecificInfo: nil, renderTimeMs: 0)
        let keyAfterBadRet = dec1.decode(stream[2], missingFrames: false, codecSpecificInfo: nil, renderTimeMs: 0)
        let gotKey1 = keyAfterBadRet == 0 && k1Sem1.wait(timeout: .now() + 5) == .success
        let inWorkAfterKey1 = waitForInWorkZero(dec1)
        let deltaAfterKey1Ret = dec1.decode(stream[3], missingFrames: false, codecSpecificInfo: nil, renderTimeMs: 0)
        let gotDelta2 = deltaAfterKey1Ret == 0 && d2Sem1.wait(timeout: .now() + 5) == .success
        let inWorkCase1 = waitForInWorkZero(dec1)
        _ = dec1.release()
        let ok1 = badDeltaRet == 0 && gotKey1 && inWorkAfterKey1 == 0 && deltaAfterKey1Ret == 0 && gotDelta2 && inWorkCase1 == 0
        print("older-fail-after-key: badDeltaRet=\(badDeltaRet) keyAfterBadRet=\(keyAfterBadRet) gotKey1=\(gotKey1) deltaAfterKey1Ret=\(deltaAfterKey1Ret) gotDelta2=\(gotDelta2) inWork=\(inWorkCase1)")

        // Case 2: corrupted keyframe fails itself; deltas must be refused until the next valid keyframe.
        let dec2 = HEVCDecoder()
        _ = dec2.startDecode(withNumberOfCores: 1)
        let k0Sem2 = DispatchSemaphore(value: 0)
        let k2Sem2 = DispatchSemaphore(value: 0)
        let d3Sem2 = DispatchSemaphore(value: 0)
        dec2.setCallback { frame in
            let ms = frame.timeStampNs / 1_000_000
            if ms == stream[0].captureTimeMs { k0Sem2.signal() }
            if ms == stream[4].captureTimeMs { k2Sem2.signal() }
            if ms == stream[5].captureTimeMs { d3Sem2.signal() }
        }
        precondition(dec2.decode(stream[0], missingFrames: false, codecSpecificInfo: nil, renderTimeMs: 0) == 0)
        precondition(k0Sem2.wait(timeout: .now() + 5) == .success)
        _ = waitForInWorkZero(dec2)

        let badKey = cloneImage(stream[2], buffer: corruptSliceTail(of: stream[2].buffer))
        let badKeyRet = dec2.decode(badKey, missingFrames: false, codecSpecificInfo: nil, renderTimeMs: 0)
        let inWorkAfterBadKey = waitForInWorkZero(dec2)
        let deltaAfterBadKeyRet = dec2.decode(stream[3], missingFrames: false, codecSpecificInfo: nil, renderTimeMs: 0)
        let nextKeyRet = dec2.decode(stream[4], missingFrames: false, codecSpecificInfo: nil, renderTimeMs: 0)
        let gotKey2 = nextKeyRet == 0 && k2Sem2.wait(timeout: .now() + 5) == .success
        _ = waitForInWorkZero(dec2)
        let deltaAfterNextKeyRet = dec2.decode(stream[5], missingFrames: false, codecSpecificInfo: nil, renderTimeMs: 0)
        let gotDelta3 = deltaAfterNextKeyRet == 0 && d3Sem2.wait(timeout: .now() + 5) == .success
        let inWorkCase2 = waitForInWorkZero(dec2)
        _ = dec2.release()
        let ok2 = badKeyRet == 0 && inWorkAfterBadKey == 0 && deltaAfterBadKeyRet != 0 && gotKey2 && deltaAfterNextKeyRet == 0 && gotDelta3 && inWorkCase2 == 0
        print("key-fails-itself: badKeyRet=\(badKeyRet) inWorkAfterBadKey=\(inWorkAfterBadKey) deltaAfterBadKeyRet=\(deltaAfterBadKeyRet) nextKeyRet=\(nextKeyRet) gotKey2=\(gotKey2) deltaAfterNextKeyRet=\(deltaAfterNextKeyRet) gotDelta3=\(gotDelta3) inWork=\(inWorkCase2)")

        return ok1 && ok2
    }

    static func testGateBookkeeping() -> Bool {
        // 1. Older frame fails after a key picture: following deltas are still accepted, inWork returns to 0.
        let g1 = HEVCDecoder.Gate()
        precondition(g1.canAccept(isKey: false))
        let oldDelta = g1.begin(isKey: false)
        precondition(g1.canAccept(isKey: true))
        let recoveryKey = g1.begin(isKey: true)
        g1.finish(oldDelta, failed: true)
        g1.finish(oldDelta, failed: true)
        let afterOldFail = g1.snapshot
        g1.finish(recoveryKey, failed: false)
        let ok1 = !afterOldFail.isBroken && afterOldFail.inWork == 1 && g1.canAccept(isKey: false) && g1.snapshot == (0, false)

        // 2. Key picture fails itself: deltas are refused until the next key picture, inWork returns to 0.
        let g2 = HEVCDecoder.Gate()
        precondition(g2.canAccept(isKey: true))
        let badKey = g2.begin(isKey: true)
        g2.finish(badKey, failed: true)
        let refusedDelta = !g2.canAccept(isKey: false)
        let takesNextKey = g2.canAccept(isKey: true)
        let goodKey = g2.begin(isKey: true)
        g2.finish(goodKey, failed: false)
        let acceptsAfterNextKey = g2.canAccept(isKey: false)
        let ok2 = refusedDelta && takesNextKey && acceptsAfterNextKey && g2.snapshot == (0, false)

        // 3. Failure from before endSession() (end()): ignored for both isBroken and new-generation inWork.
        let g3 = HEVCDecoder.Gate()
        let beforeEnd = g3.begin(isKey: false)
        g3.endSession()
        let inNewGen = g3.begin(isKey: false)
        g3.finish(beforeEnd, failed: true)
        let mid3 = g3.snapshot
        g3.finish(inNewGen, failed: false)
        let ok3 = mid3 == (1, false) && g3.canAccept(isKey: false) && g3.snapshot == (0, false)

        // 4. Direct error path & duplicate finish: inWork goes down exactly once, same keyframe and generation rule applies.
        let g4 = HEVCDecoder.Gate()
        let directKey = g4.begin(isKey: true)
        let otherInFlight = g4.begin(isKey: false)
        // Simulate callback + direct error!=noErr calling finish twice on the same ticket.
        g4.finish(directKey, failed: true)
        g4.finish(directKey, failed: true)
        let mid4 = g4.snapshot
        g4.finish(otherInFlight, failed: false)
        let afterDirectKey = g4.snapshot
        let ok4 = mid4 == (1, true) && afterDirectKey == (0, true) && !g4.canAccept(isKey: false)

        print("gate-bookkeeping: olderAfterKey=\(ok1) keyFailsSelf=\(ok2) beforeEndIgnored=\(ok3) directErrorOnce=\(ok4)")
        return ok1 && ok2 && ok3 && ok4
    }

    static func main() {
        let ok = testGateBookkeeping() && testBurstLimit() && testRecoveryCases()
        exit(ok ? 0 : 1)
    }
}
