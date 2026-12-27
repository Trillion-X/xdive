// Run with test-encoder-faults.sh. No capture or peer connection.
private extension SharedVideoEncoder {
    var tableCount: Int { queue.sync { tables.count } }
    var seatCount: Int { queue.sync { tables.values.reduce(0) { $0 + $1.seats.count } } }
}

private extension Table {
    var currentRate: Int { rate }
    var hasWaiting: Bool { waiting != nil }
    func stall(until resume: DispatchSemaphore) { chip.async { resume.wait() } }
    func waitForChip() { chip.sync {} }
}

private extension SharedVideoEncoder.Seat {
    func waitForQueue() { all.queue.sync {} }
    func stallChip(until resume: DispatchSemaphore) { all.queue.sync { table!.stall(until: resume) } }
    func waitForChip() { let t = all.queue.sync { table }; t?.waitForChip() }
    var currentTableRate: Int? { all.queue.sync { table?.currentRate } }
    var currentTableSeatCount: Int { all.queue.sync { table?.seats.count ?? 0 } }
    var tableHasWaiting: Bool { all.queue.sync { table?.hasWaiting ?? false } }
    var isSeated: Bool { all.queue.sync { table != nil } }
    var stateSnapshot: (screen: String?, hasClock: Bool, asked: Double, keyIsThere: Int64, shrink: Int, needsKey: Bool) {
        all.queue.sync { (screen, clock != nil, asked, keyIsThere, shrink, needsKey) }
    }
}

private func makePixelBuffer(width: Int, height: Int, seed: UInt8, screen: String = "s1") -> CVPixelBuffer {
    var pixels: CVPixelBuffer?
    precondition(CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &pixels) == kCVReturnSuccess)
    let buf = pixels!
    CVPixelBufferLockBaseAddress(buf, [])
    if let base = CVPixelBufferGetBaseAddress(buf) {
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buf)
        let ptr = base.assumingMemoryBound(to: UInt8.self)
        for y in 0..<height {
            let row = ptr + y * bytesPerRow
            for x in 0..<width {
                let v = UInt8((x &* 37 &+ y &* 17 &+ Int(seed) &* 53) & 0xFF)
                row[x * 4 + 0] = v
                row[x * 4 + 1] = v ^ seed
                row[x * 4 + 2] = UInt8((x ^ y ^ Int(seed)) & 0xFF)
                row[x * 4 + 3] = 255
            }
        }
    }
    CVPixelBufferUnlockBaseAddress(buf, [])
    SharedVideoEncoder.mark(buf, screen: screen)
    return buf
}

private func makeSettings(width: UInt16, height: UInt16, kbit: UInt32) -> RTCVideoEncoderSettings {
    let settings = RTCVideoEncoderSettings()
    settings.width = width
    settings.height = height
    settings.startBitrate = kbit
    return settings
}

private func makeFrame(_ pixels: CVPixelBuffer, ms: Int64) -> RTCVideoFrame {
    RTCVideoFrame(buffer: RTCCVPixelBuffer(pixelBuffer: pixels), rotation: ._0, timeStampNs: ms * 1_000_000)
}

private func testFault1() -> Bool {
    let shared = SharedVideoEncoder()
    let seatA = SharedVideoEncoder.Seat(shared, .h264, pace: 60)
    let gotA = DispatchSemaphore(value: 0)
    seatA.setCallback { _, _ in gotA.signal(); return true }
    _ = seatA.startEncode(with: makeSettings(width: 64, height: 64, kbit: 5000), numberOfCores: 1)
    let buf = makePixelBuffer(width: 64, height: 64, seed: 1)
    precondition(seatA.encode(makeFrame(buf, ms: 1000), codecSpecificInfo: nil, frameTypes: []) == 0)
    guard gotA.wait(timeout: .now() + 10) == .success else { print("fault1: no initial frame"); return false }
    let tablesBefore = shared.tableCount

    _ = seatA.release()
    seatA.waitForQueue()
    let tablesAfterRelease = shared.tableCount

    // setBitrate after release must not resurrect seatA at a table.
    _ = seatA.setBitrate(200, framerate: 30)
    seatA.waitForQueue()
    let tablesAfterLateBitrate = shared.tableCount
    let leakedSeats = shared.seatCount

    // A new viewer joining the same screen must not share a table or be capped to seatA's 200 kbit.
    let seatB = SharedVideoEncoder.Seat(shared, .h264, pace: 60)
    let gotB = DispatchSemaphore(value: 0)
    seatB.setCallback { _, _ in gotB.signal(); return true }
    _ = seatB.startEncode(with: makeSettings(width: 64, height: 64, kbit: 5000), numberOfCores: 1)
    precondition(seatB.encode(makeFrame(buf, ms: 2000), codecSpecificInfo: nil, frameTypes: []) == 0)
    guard gotB.wait(timeout: .now() + 10) == .success else { print("fault1: no frame for seatB"); return false }
    seatB.waitForQueue()
    let seatBTableSeats = seatB.currentTableSeatCount
    let seatBTableRate = seatB.currentTableRate ?? 0
    _ = seatB.release()
    seatB.waitForQueue()
    let tablesAfterAllLeave = shared.tableCount

    print("fault1: tables=\(tablesBefore)->\(tablesAfterRelease)->\(tablesAfterLateBitrate)->\(tablesAfterAllLeave) leakedSeats=\(leakedSeats) seatBTableSeats=\(seatBTableSeats) seatBTableRate=\(seatBTableRate)")
    return tablesBefore == 1 && tablesAfterRelease == 0 && tablesAfterLateBitrate == 0 && leakedSeats == 0 && seatBTableSeats == 1 && seatBTableRate == 5000 && tablesAfterAllLeave == 0
}

private func testFault2() -> Bool {
    let shared = SharedVideoEncoder()
    let seatA = SharedVideoEncoder.Seat(shared, .h264, pace: 60)
    let gotFirst = DispatchSemaphore(value: 0)
    seatA.setCallback { _, _ in gotFirst.signal(); return true }
    // 1280x720 at 100 kbit triggers shrink=2 (640x360) and pushes keyIsThere far past 1000ms.
    _ = seatA.startEncode(with: makeSettings(width: 1280, height: 720, kbit: 100), numberOfCores: 1)
    let bigBuf = makePixelBuffer(width: 1280, height: 720, seed: 7)
    precondition(seatA.encode(makeFrame(bigBuf, ms: 1000), codecSpecificInfo: nil, frameTypes: []) == 0)
    guard gotFirst.wait(timeout: .now() + 10) == .success else { print("fault2: no initial frame"); return false }
    seatA.waitForQueue()
    let before = seatA.stateSnapshot

    // Another viewer sits at the 640x360 table.
    let seatB = SharedVideoEncoder.Seat(shared, .h264, pace: 60)
    let gotB = DispatchSemaphore(value: 0)
    seatB.setCallback { image, _ in if image.captureTimeMs >= 1100 { gotB.signal() }; return true }
    _ = seatB.startEncode(with: makeSettings(width: 640, height: 360, kbit: 220), numberOfCores: 1)

    // Returning viewer: release -> startEncode (before setCallback) -> setBitrate.
    // 220 kbit is below the shrink=2 hysteresis threshold (276) but above the fresh threshold (184).
    _ = seatA.release()
    _ = seatA.startEncode(with: makeSettings(width: 1280, height: 720, kbit: 220), numberOfCores: 1)
    seatA.waitForQueue()
    let afterStart = seatA.stateSnapshot
    _ = seatA.setBitrate(220, framerate: 30)
    seatA.waitForQueue()
    let joinedWhileCbNil = seatA.isSeated

    // SeatB produces a keyframe while seatA has callback == nil.
    precondition(seatB.encode(makeFrame(bigBuf, ms: 1100), codecSpecificInfo: nil, frameTypes: [NSNumber(value: RTCFrameType.videoFrameKey.rawValue)]) == 0)
    guard gotB.wait(timeout: .now() + 10) == .success else { print("fault2: no frame for seatB"); return false }
    seatA.waitForQueue()
    let needsKeyAfterNilDrop = seatA.stateSnapshot.needsKey

    // Now seatA sets callback and submits its first frame after restart.
    let gotAfterRestart = DispatchSemaphore(value: 0)
    var restartedKey = false, restartedWidth: Int32 = 0
    seatA.setCallback { image, _ in
        if image.captureTimeMs == 1200 {
            restartedKey = image.frameType == .videoFrameKey
            restartedWidth = image.encodedWidth
            gotAfterRestart.signal()
        }
        return true
    }
    precondition(seatA.encode(makeFrame(bigBuf, ms: 1200), codecSpecificInfo: nil, frameTypes: [NSNumber(value: RTCFrameType.videoFrameKey.rawValue)]) == 0)
    let delivered = gotAfterRestart.wait(timeout: .now() + 5) == .success
    _ = seatA.release()
    _ = seatB.release()
    seatA.waitForQueue()

    print("fault2: beforeShrink=\(before.shrink) afterStart=(screen=\(afterStart.screen ?? "nil"),clock=\(afterStart.hasClock),asked=\(afterStart.asked),keyIsThereMs=\(afterStart.keyIsThere / 1_000_000),shrink=\(afterStart.shrink)) joinedWhileCbNil=\(joinedWhileCbNil) needsKeyAfterNilDrop=\(needsKeyAfterNilDrop) delivered=\(delivered) key=\(restartedKey) width=\(restartedWidth)")
    return before.shrink == 2
        && afterStart.screen == nil && !afterStart.hasClock && afterStart.asked == 0 && afterStart.keyIsThere == 0 && afterStart.shrink == 1
        && !joinedWhileCbNil && needsKeyAfterNilDrop && delivered && restartedKey && restartedWidth == 1280
}

private func makeNoisyPixelBuffer(width: Int, height: Int, seed: UInt64, screen: String = "s1") -> CVPixelBuffer {
    var pixels: CVPixelBuffer?
    precondition(CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &pixels) == kCVReturnSuccess)
    let buf = pixels!
    CVPixelBufferLockBaseAddress(buf, [])
    if let base = CVPixelBufferGetBaseAddress(buf) {
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buf)
        let ptr = base.assumingMemoryBound(to: UInt8.self)
        var state = seed ^ 0x9E37_79B9_7F4A_7C15
        for y in 0..<height {
            let row = ptr + y * bytesPerRow
            for x in 0..<width {
                state ^= state << 13
                state ^= state >> 7
                state ^= state << 17
                row[x * 4 + 0] = UInt8(truncatingIfNeeded: state)
                row[x * 4 + 1] = UInt8(truncatingIfNeeded: state >> 8)
                row[x * 4 + 2] = UInt8(truncatingIfNeeded: state >> 16)
                row[x * 4 + 3] = 255
            }
        }
    }
    CVPixelBufferUnlockBaseAddress(buf, [])
    SharedVideoEncoder.mark(buf, screen: screen)
    return buf
}

private func testFault3() -> Bool {
    let shared = SharedVideoEncoder()
    let seat = SharedVideoEncoder.Seat(shared, .h264, pace: 60)
    let lock = NSLock()
    var received: [Int64] = []
    let gotFirst = DispatchSemaphore(value: 0), gotFinal = DispatchSemaphore(value: 0)
    seat.setCallback { image, _ in
        lock.withLock { received.append(image.captureTimeMs) }
        if image.captureTimeMs == 1000 { gotFirst.signal() }
        if image.captureTimeMs == 2040 { gotFinal.signal() }
        return true
    }
    _ = seat.startEncode(with: makeSettings(width: 256, height: 256, kbit: 500), numberOfCores: 1)
    let b0 = makeNoisyPixelBuffer(width: 256, height: 256, seed: 1)
    let b1 = makeNoisyPixelBuffer(width: 256, height: 256, seed: 2)
    let b2 = makeNoisyPixelBuffer(width: 256, height: 256, seed: 3)
    let b3 = makeNoisyPixelBuffer(width: 256, height: 256, seed: 4)
    precondition(seat.encode(makeFrame(b0, ms: 1000), codecSpecificInfo: nil, frameTypes: []) == 0)
    guard gotFirst.wait(timeout: .now() + 10) == .success else { print("fault3: no initial frame"); return false }

    let resume = DispatchSemaphore(value: 0)
    seat.stallChip(until: resume)
    precondition(seat.encode(makeFrame(b1, ms: 2000), codecSpecificInfo: nil, frameTypes: []) == 0)
    seat.waitForQueue()
    precondition(seat.encode(makeFrame(b2, ms: 2020), codecSpecificInfo: nil, frameTypes: []) == 0)
    seat.waitForQueue()
    precondition(seat.encode(makeFrame(b3, ms: 2040), codecSpecificInfo: nil, frameTypes: []) == 0)
    seat.waitForQueue()
    let queuedInWaiting = seat.tableHasWaiting
    resume.signal()

    let delivered = gotFinal.wait(timeout: .now() + 3) == .success
    seat.waitForChip()
    seat.waitForQueue()
    let waitingAfter = seat.tableHasWaiting
    let times = lock.withLock { received }
    _ = seat.release()
    seat.waitForQueue()

    print("fault3: queuedInWaiting=\(queuedInWaiting) receivedMs=\(times) final2040Delivered=\(delivered) waitingAfter=\(waitingAfter)")
    return queuedInWaiting && delivered && !waitingAfter
}

private func runStallCase(finalIsKey: Bool) -> (delivered: Bool, isKey: Bool, times: [Int64]) {
    let shared = SharedVideoEncoder()
    let seat = SharedVideoEncoder.Seat(shared, .h264, pace: 60)
    let lock = NSLock()
    var received: [Int64] = [], finalKey = false
    let gotFirst = DispatchSemaphore(value: 0), gotFinal = DispatchSemaphore(value: 0)
    seat.setCallback { image, _ in
        lock.withLock { received.append(image.captureTimeMs) }
        if image.captureTimeMs == 1000 { gotFirst.signal() }
        if image.captureTimeMs == 2040 {
            finalKey = image.frameType == .videoFrameKey
            gotFinal.signal()
        }
        return true
    }
    _ = seat.startEncode(with: makeSettings(width: 64, height: 64, kbit: 5000), numberOfCores: 1)
    let b0 = makePixelBuffer(width: 64, height: 64, seed: 10)
    let b1 = makePixelBuffer(width: 64, height: 64, seed: 11)
    let b2 = makePixelBuffer(width: 64, height: 64, seed: 12)
    let b3 = makePixelBuffer(width: 64, height: 64, seed: 13)
    precondition(seat.encode(makeFrame(b0, ms: 1000), codecSpecificInfo: nil, frameTypes: []) == 0)
    guard gotFirst.wait(timeout: .now() + 10) == .success else { return (false, false, []) }

    let resume = DispatchSemaphore(value: 0)
    seat.stallChip(until: resume)
    precondition(seat.encode(makeFrame(b1, ms: 2000), codecSpecificInfo: nil, frameTypes: []) == 0)
    seat.waitForQueue()
    precondition(seat.encode(makeFrame(b2, ms: 2020), codecSpecificInfo: nil, frameTypes: []) == 0)
    seat.waitForQueue()
    let types: [NSNumber] = finalIsKey ? [NSNumber(value: RTCFrameType.videoFrameKey.rawValue)] : []
    precondition(seat.encode(makeFrame(b3, ms: 2040), codecSpecificInfo: nil, frameTypes: types) == 0)
    seat.waitForQueue()

    Thread.sleep(forTimeInterval: 1.05)
    resume.signal()

    let delivered = gotFinal.wait(timeout: .now() + 3) == .success
    seat.waitForChip()
    seat.waitForQueue()
    let times = lock.withLock { received }
    _ = seat.release()
    seat.waitForQueue()
    return (delivered, finalKey, times)
}

private func testFault4() -> Bool {
    let keyCase = runStallCase(finalIsKey: true)
    let deltaCase = runStallCase(finalIsKey: false)
    print("fault4: keyCase=(delivered=\(keyCase.delivered),key=\(keyCase.isKey),receivedMs=\(keyCase.times)) deltaCase=(delivered=\(deltaCase.delivered),receivedMs=\(deltaCase.times))")
    return keyCase.delivered && keyCase.isKey && deltaCase.delivered
}

@main
struct EncoderFaults {
    static func main() {
        let which = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "all"
        var ok = true
        if which == "all" || which == "fault1" { ok = testFault1() && ok }
        if which == "all" || which == "fault2" { ok = testFault2() && ok }
        if which == "all" || which == "fault3" { ok = testFault3() && ok }
        if which == "all" || which == "fault4" { ok = testFault4() && ok }
        exit(ok ? 0 : 1)
    }
}
