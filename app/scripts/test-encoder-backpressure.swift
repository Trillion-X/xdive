// Run with test-encoder-backpressure.sh. No capture or peer connection.
private extension Table {
    func stall(until resume: DispatchSemaphore) { chip.async { resume.wait() } }
    func waitForShutdown() { chip.sync {} }
}

private extension SharedVideoEncoder.Seat {
    func stallChip(until resume: DispatchSemaphore) { all.queue.sync { table!.stall(until: resume) } }
    func waitForInput() { all.queue.sync {} }
    func stop() {
        let current = all.queue.sync { table }
        _ = release()
        waitForInput()
        current?.waitForShutdown()
    }
}

@main
struct EncoderBackpressure {
    // Each attachment lives exactly as long as its pixel buffer.
    final class Lifetime: NSObject {
        static let lock = NSLock()
        static var live = 0
        override init() {
            super.init()
            Self.lock.withLock { Self.live += 1 }
        }
        deinit { Self.lock.withLock { Self.live -= 1 } }
    }

    static func main() {
        let encoder = SharedVideoEncoder.Seat(SharedVideoEncoder(), .h264, pace: 60)
        let settings = RTCVideoEncoderSettings()
        settings.width = 64
        settings.height = 64
        settings.startBitrate = 5000
        let blocked = DispatchSemaphore(value: 0), resume = DispatchSemaphore(value: 0), received = DispatchSemaphore(value: 0)
        let count = 4096, slowChip = CommandLine.arguments.last == "chip"
        var next: Int64?, key = false, bytes = 0
        encoder.setCallback { image, _ in
            if image.captureTimeMs == 1000 {
                blocked.signal()
                if !slowChip { resume.wait() }
            } else if next == nil && (!slowChip || image.captureTimeMs == 2000 + count * 20) {
                next = image.captureTimeMs
                key = image.frameType == .videoFrameKey
                received.signal()
            }
            return true
        }
        _ = encoder.startEncode(with: settings, numberOfCores: 1)

        func submit(_ id: Int) {
            autoreleasepool {
                var pixels: CVPixelBuffer?
                precondition(CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_32BGRA, nil, &pixels) == kCVReturnSuccess)
                bytes = CVPixelBufferGetDataSize(pixels!)
                if id > 0 { CVBufferSetAttachment(pixels!, "test" as CFString, Lifetime(), .shouldNotPropagate) }
                let ms = id == 0 ? 1000 : 2000 + id * 20
                let frame = RTCVideoFrame(buffer: RTCCVPixelBuffer(pixelBuffer: pixels!), rotation: ._0, timeStampNs: Int64(ms) * 1_000_000)
                // Ask on a picture that will be displaced. Its replacement must still be a key frame.
                let types: [NSNumber] = id == (slowChip ? count / 2 : 1) ? [NSNumber(value: RTCFrameType.videoFrameKey.rawValue)] : []
                precondition(encoder.encode(frame, codecSpecificInfo: nil, frameTypes: types) == 0)
            }
        }

        submit(0)
        guard blocked.wait(timeout: .now() + 10) == .success else { print("No initial frame"); exit(2) }
        if slowChip { encoder.stallChip(until: resume) }
        var peak = 0
        for id in 1...count {
            submit(id)
            if slowChip { encoder.waitForInput() }
            peak = max(peak, Lifetime.lock.withLock { Lifetime.live })
        }
        let stage = slowChip ? "Chip" : "Callback"
        print("\(stage): \(count) frames, peak retained after submit \(peak) (\(bytes * peak) bytes of pixel data)")
        resume.signal()
        guard received.wait(timeout: .now() + 10) == .success else { print("Missing expected frame after stall"); exit(2) }
        let id = (next! - 2000) / 20
        print("Received \(id), key \(key)")
        encoder.stop()
        let remaining = Lifetime.lock.withLock { Lifetime.live }
        print("Buffers after shutdown: \(remaining)")
        if peak != (slowChip ? 3 : 1) || id != count || !key || remaining != 0 { exit(1) }
    }
}
