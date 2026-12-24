import CoreVideo
import Foundation

/// Hands each picture to WebRTC from the capture queue. Lock-protected, so the main actor is never waited for:
/// a busy interface cannot stall the picture or hold capture buffers. close() ends delivery at once, from any thread.
final class RoomPictureSink: @unchecked Sendable {
    typealias Deliver = (CVPixelBuffer, Int64) -> Void

    private let lock = NSLock()
    private var deliver: Deliver?
    private var latest: CVPixelBuffer?
    private var pacer = StillPicturePacer()
    private let clock: () -> TimeInterval
    /// Pictures that came in from capture, and pictures handed to WebRTC (counts for the measurement).
    private var pushed = 0
    private var handed = 0
    /// A keep-out choice is being applied: no picture is kept or sent until the new filter is in.
    private var held = false

    init(clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }, deliver: @escaping Deliver) {
        self.clock = clock
        self.deliver = deliver
    }

    /// From the capture queue: one new picture. Its timestamp is taken here, when it is handed over.
    func push(_ buffer: CVPixelBuffer) {
        lock.lock()
        defer { lock.unlock() }
        pushed += 1
        guard !held, let deliver else { return }
        latest = buffer
        pacer.noteSent(now: clock())
        handed += 1
        deliver(buffer, Int64(DispatchTime.now().uptimeNanoseconds))
    }

    func counts() -> (pushed: Int, handed: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (pushed, handed)
    }

    /// From the main actor's tick: the latest picture again, when half a second has passed without one.
    func resendIfDue() {
        lock.lock()
        defer { lock.unlock() }
        guard !held, let deliver, let latest else { return }
        let now = clock()
        guard pacer.isDue(now: now) else { return }
        pacer.noteSent(now: now)
        handed += 1
        deliver(latest, Int64(DispatchTime.now().uptimeNanoseconds))
    }

    /// Someone (re)connected: the still picture is due at once.
    func restartStill() {
        lock.lock()
        defer { lock.unlock() }
        pacer.sendNext()
    }

    func latestPicture() -> CVPixelBuffer? {
        lock.lock()
        defer { lock.unlock() }
        return latest
    }

    /// A keep-out choice was made: the stored picture goes at once (it may show what is now kept out), and pictures
    /// are dropped until `release()`, so nothing from before the new filter reaches a friend or a late joiner.
    func hold() {
        lock.lock()
        defer { lock.unlock() }
        held = true
        latest = nil
    }

    /// The new filter is in: pictures flow again.
    func release() {
        lock.lock()
        defer { lock.unlock() }
        held = false
    }

    /// Ends delivery. Nothing is delivered after this.
    func close() {
        lock.lock()
        defer { lock.unlock() }
        deliver = nil
        latest = nil
    }
}
