import Foundation

/// The push-to-talk utterance being said, kept until a brain has it, so a brain restart that cuts it is answered from
/// its first sample: the audio is sent again to the new brain, then its end if the key was let go meanwhile. Bounded
/// (60 s of 24 kHz mono PCM16, 48 bytes per ms). Ported from Qwen-Live-Harness, packages/qwen-live-harness/src/realtime/
/// recovery-input.ts (the bounded history of the real microphone, never silence; BYTES_PER_MS there is 32 for 16 kHz).
/// Microphone chunks arrive on the audio thread while the brain connection is restored on the main thread, so every
/// access takes the lock.
public final class RecoveryAudio {
    public static let bytesPerMs = 24_000 * 2 / 1_000
    public static let maxBytes = 60_000 * bytesPerMs

    private let lock = NSLock()
    private var frames: [Data] = []
    private var bytes = 0
    private var isOpen = false
    private var isEnded = false
    private var dictation = false

    public init() {}

    /// An utterance is being said and no brain has confirmed its end.
    public var open: Bool {
        lock.withLock { isOpen }
    }

    /// The person let the key go while no brain was connected: its end is still to be sent.
    public var ended: Bool {
        lock.withLock { isEnded }
    }

    /// Dictation ends only when the person says so and may go to the message box, so its replay says which it is.
    public var isDictation: Bool {
        lock.withLock { dictation }
    }

    public func begin(dictation: Bool = false) {
        lock.withLock {
            self.dictation = dictation
            frames.removeAll()
            bytes = 0
            isOpen = true
            isEnded = false
        }
    }

    public func append(_ chunk: Data) {
        lock.withLock {
            guard isOpen else { return }
            frames.append(chunk)
            bytes += chunk.count
            while bytes > Self.maxBytes, let first = frames.first {
                frames.removeFirst()
                bytes -= first.count
            }
        }
    }

    /// The utterance so far, from its first sample still held.
    public func snapshot() -> Data {
        lock.withLock { frames.reduce(into: Data()) { $0.append($1) } }
    }

    /// The person let the key go; the end is sent now or, without a brain, after the next one connects.
    public func end() {
        lock.withLock { isEnded = true }
    }

    /// The utterance's end reached a brain: nothing is kept.
    public func finish() {
        lock.withLock {
            frames.removeAll()
            bytes = 0
            isOpen = false
            isEnded = false
        }
    }
}
