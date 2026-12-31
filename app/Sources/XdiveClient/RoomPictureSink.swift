import CoreVideo
import Foundation
import ShareLiveData

/// Hands each picture to WebRTC from the capture queue. Lock-protected, so the main actor is never waited for:
/// a busy interface cannot stall the picture or hold capture buffers. close() ends delivery at once, from any thread.
final class RoomPictureSink: @unchecked Sendable {
    /// Why a picture goes out.
    enum Reason {
        case new
        /// The screen stands still. The same picture goes again right away, a while long, and gets sharper each time (SharedVideoEncoder).
        case sharper
        /// The same picture for everybody, twice a second.
        case still
    }
    typealias Deliver = (CVPixelBuffer, Int64, Reason) -> Void

    /// How soon a picture goes again to get sharper, how often, and for how long. A film has a new one before that.
    static let sharperAfter = 0.05, sharperEvery = 1.0 / 60, sharperFor = 2.0

    private let lock = NSLock()
    private var deliver: Deliver?
    private var latest: CVPixelBuffer?
    private var captured: UInt64?
    private let protection: ScreensCaptureProtection
    /// The longer side of the last picture, in pixels. Kept when the picture is not.
    private var longest: Int?
    private var pacer = StillPicturePacer()
    private let clock: () -> TimeInterval
    /// Pictures that came in from capture, and pictures handed to WebRTC (counts for the measurement).
    private var pushed = 0
    private var handed = 0
    /// A keep-out choice is being applied: no picture is kept or sent until the new filter is in.
    private var held = false
    /// Who waits for the next picture.
    private var waiting: [() -> Void] = []
    /// When the last new one came, or somebody who has none yet, and what makes the last one sharper after that.
    private var changedAt = 0.0
    private var sharpening: DispatchSourceTimer?
    private let queue = DispatchQueue(label: "ai.xdive.room-picture-sink", qos: .userInteractive)

    init(clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         protection: ScreensCaptureProtection = OwnWindows.screensProtection, deliver: @escaping Deliver) {
        (self.clock, self.protection, self.deliver) = (clock, protection, deliver)
    }

    /// From the capture queue: one new picture. Its timestamp is taken here, when it is handed over.
    func push(_ buffer: CVPixelBuffer, captured: UInt64 = DispatchTime.now().uptimeNanoseconds) {
        lock.lock()
        defer { lock.unlock() }
        pushed += 1
        guard !held, deliver != nil else { return }
        (latest, self.captured) = (buffer, captured)
        longest = max(CVPixelBufferGetWidth(buffer), CVPixelBufferGetHeight(buffer))
        send(.new)
        sharpen()
        tellWaiting()
    }

    /// Holding the lock.
    private func tellWaiting() {
        for tell in waiting { tell() }
        waiting = []
    }

    // MARK: Hidden

    /// No other picture comes for now, and this one may show what has to be hidden by now. So it is black. False: that couldn't be done.
    func blacken(_ picture: CVPixelBuffer?) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let latest, latest === picture else { return true }
        let all = LiveArea(x: 0, y: 0, w: Int32(CVPixelBufferGetWidth(latest)), h: Int32(CVPixelBufferGetHeight(latest)))
        guard let black = Blackener().copy(of: latest, black: [all]) else { return false }
        (self.latest, captured) = (black, nil)
        send(.new)
        sharpen()
        return true
    }

    /// Comes at once, unless pictures are held: then friends keep the one they have until the next one.
    func afterHold(_ then: @escaping () -> Void) {
        lock.lock()
        defer { lock.unlock() }
        if latest == nil, pushed > 0, deliver != nil { waiting.append(then) } else { then() }
    }

    /// Holding the lock. Its time is that of its sending, so pictures are never older than the one before.
    private func send(_ reason: Reason) {
        guard !held, let deliver, let latest else { return }
        func handOff() {
            if reason != .sharper {
                pacer.noteSent(now: clock())
                handed += 1
            }
            deliver(latest, Int64(DispatchTime.now().uptimeNanoseconds), reason)
        }
        if let captured {
            let admitted = protection.publish(at: captured, allowed: { true }) {
                handOff()
                return true
            }
            if admitted == nil { (self.latest, self.captured) = (nil, nil) }
        } else {
            handOff()
        }
    }

    // MARK: Sharper

    /// Holding the lock.
    private func sharpen() {
        changedAt = clock()
        guard sharpening == nil else { return }
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        timer.schedule(deadline: .now() + Self.sharperEvery, repeating: Self.sharperEvery, leeway: .milliseconds(1))
        timer.setEventHandler { [weak self] in self?.sharperIfStill() }
        timer.resume()
        sharpening = timer
    }

    /// Every sixtieth of a second for as long as something moves, and a while after.
    func sharperIfStill() {
        lock.lock()
        defer { lock.unlock() }
        guard let timer = sharpening else { return }
        let since = clock() - changedAt
        if held || latest == nil || since > Self.sharperFor {
            timer.cancel()
            sharpening = nil
        } else if since >= Self.sharperAfter { send(.sharper) }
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
        guard pacer.isDue(now: clock()) else { return }
        send(.still)
    }

    /// Someone (re)connected: the still picture is due at once, and gets sharp for them too.
    func restartStill() {
        lock.lock()
        defer { lock.unlock() }
        pacer.sendNext()
        if !held, latest != nil { sharpen() }
    }

    var longestSide: Int? {
        lock.lock()
        defer { lock.unlock() }
        return longest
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
        (latest, captured) = (nil, nil)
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
        (latest, captured) = (nil, nil)
        sharpening?.cancel()
        sharpening = nil
        tellWaiting()
    }
}
