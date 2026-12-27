// Run with test-encoder-faults.sh. No capture or peer connection.
private extension SharedVideoEncoder {
    var tableCount: Int { queue.sync { tables.count } }
    var seatCount: Int { queue.sync { tables.values.reduce(0) { $0 + $1.seats.count } } }
}

private extension Table {
    var currentRate: Int { rate }
}

private extension SharedVideoEncoder.Seat {
    func waitForQueue() { all.queue.sync {} }
    var currentTableRate: Int? { all.queue.sync { table?.currentRate } }
    var currentTableSeatCount: Int { all.queue.sync { table?.seats.count ?? 0 } }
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

@main
struct EncoderFaults {
    static func main() {
        let which = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "all"
        var ok = true
        if which == "all" || which == "fault1" { ok = testFault1() && ok }
        exit(ok ? 0 : 1)
    }
}
