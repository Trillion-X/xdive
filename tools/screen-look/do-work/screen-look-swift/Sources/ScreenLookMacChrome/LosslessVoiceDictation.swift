import AVFoundation
import Foundation
import Speech

/// Thread-safe box so a continuously running `AVAudioEngine` mic tap can seamlessly hand audio
/// buffers to a freshly rotated `SFSpeechAudioBufferRecognitionRequest` with 0ms audio gap.
public final class ActiveSpeechRequestBox: @unchecked Sendable {
    private let lock = NSLock()
    private var current: SFSpeechAudioBufferRecognitionRequest? = nil

    public init() {}

    public func set(_ req: SFSpeechAudioBufferRecognitionRequest?) {
        lock.lock()
        current = req
        lock.unlock()
    }

    public func append(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        let req = current
        lock.unlock()
        req?.append(buffer)
    }

    public func endAndClear() {
        lock.lock()
        let req = current
        current = nil
        lock.unlock()
        req?.endAudio()
    }
}

/// Pure, unit-tested monotonic multi-segment voice transcript accumulator.
/// Defeats macOS `SFSpeechRecognizer`'s silent ~30-second / pause utterance buffer resets so
/// prior spoken sentences are NEVER wiped when a new segment starts.
public struct VoiceTranscriptAccumulator: Equatable, Sendable {
    public private(set) var committedSegments: [String] = []
    public private(set) var currentSegment: String = ""
    public private(set) var lastSegmentPeak: String = ""

    public init() {}

    public var combinedText: String {
        var parts = committedSegments
        let cur = currentSegment.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cur.isEmpty { parts.append(cur) }
        return parts.joined(separator: " ")
    }

    public static func normalizedWords(_ text: String) -> [String] {
        text.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
    }

    public static func isContinuationOf(_ previous: String, incoming: String) -> Bool {
        let prevWords = normalizedWords(previous)
        let nextWords = normalizedWords(incoming)
        guard !prevWords.isEmpty, !nextWords.isEmpty else { return false }
        let checkCount = min(3, min(prevWords.count, nextWords.count))
        for i in 0..<checkCount {
            if prevWords[i] == nextWords[i]
                || prevWords[i].hasPrefix(nextWords[i])
                || nextWords[i].hasPrefix(prevWords[i]) {
                return true
            }
        }
        // Also treat as continuation if incoming starts with a near-prefix of previous (e.g. "OK" vs "Okay")
        let prevWindow = Set(prevWords.prefix(3))
        let nextWindow = Set(nextWords.prefix(3))
        return !prevWindow.isDisjoint(with: nextWindow)
    }

    public mutating func commitCurrentPeakIfNeeded() {
        let candidate = (!currentSegment.isEmpty ? currentSegment : lastSegmentPeak)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let best = (lastSegmentPeak.count > candidate.count && !Self.isContinuationOf(lastSegmentPeak, incoming: candidate))
            ? lastSegmentPeak.trimmingCharacters(in: .whitespacesAndNewlines)
            : candidate
        if !best.isEmpty, committedSegments.last?.lowercased() != best.lowercased() {
            committedSegments.append(best)
        }
        currentSegment = ""
        lastSegmentPeak = ""
    }

    @discardableResult
    public mutating func ingest(_ rawIncoming: String, isFinal: Bool = false) -> String {
        let incoming = rawIncoming.trimmingCharacters(in: .whitespacesAndNewlines)
        if !lastSegmentPeak.isEmpty {
            let prevWords = Self.normalizedWords(lastSegmentPeak)
            if incoming.isEmpty {
                commitCurrentPeakIfNeeded()
            } else if prevWords.count >= 2 && !Self.isContinuationOf(lastSegmentPeak, incoming: incoming) {
                let preserved = lastSegmentPeak.trimmingCharacters(in: .whitespacesAndNewlines)
                if !preserved.isEmpty && committedSegments.last?.lowercased() != preserved.lowercased() {
                    committedSegments.append(preserved)
                }
                currentSegment = incoming
                lastSegmentPeak = incoming
            } else {
                currentSegment = incoming
                if incoming.count >= lastSegmentPeak.count || Self.isContinuationOf(lastSegmentPeak, incoming: incoming) {
                    lastSegmentPeak = incoming
                }
            }
        } else if !incoming.isEmpty {
            currentSegment = incoming
            lastSegmentPeak = incoming
        }

        if isFinal {
            commitCurrentPeakIfNeeded()
        }
        return combinedText
    }

    public mutating func reset() {
        committedSegments = []
        currentSegment = ""
        lastSegmentPeak = ""
    }
}

/// How loud a microphone buffer sounds, on a decibel scale (-58 dBFS is silence, -16 is full).
/// Another part of the app can hold the microphone in voice-processing mode, which hands this
/// engine several raw, quiet channels: the loudest one counts, and quiet speech still reads.
public enum DictationLevel {
    public static let bandCount = 12

    public static func perceptual(rms: Double) -> Double {
        guard rms.isFinite, rms > 0 else { return 0 }
        let norm = min(1, max(0, (20 * log10(rms) + 58) / 42))
        return pow(norm, 0.72)
    }

    public static func measure(_ buffer: AVAudioPCMBuffer) -> (level: Double, bands: [Double])? {
        let n = Int(buffer.frameLength)
        guard let data = buffer.floatChannelData, n >= bandCount else { return nil }
        // Interleaved audio keeps every channel in the first pointer, `stride` samples apart.
        let stride = buffer.stride
        func rms(_ channel: Int, _ range: Range<Int>) -> Double {
            let samples = buffer.format.isInterleaved ? data[0] + channel : data[channel]
            var sum = 0.0
            for i in range { let v = Double(samples[i * stride]); sum += v * v }
            return (sum / Double(max(1, range.count))).squareRoot()
        }
        let levels = (0..<Int(buffer.format.channelCount)).map { rms($0, 0..<n) }
        guard let loudest = levels.indices.max(by: { levels[$0] < levels[$1] }) else { return nil }
        let chunk = n / bandCount
        let bands = (0..<bandCount).map { perceptual(rms: rms(loudest, ($0 * chunk)..<(($0 + 1) * chunk))) }
        return (perceptual(rms: levels[loudest]), bands)
    }
}

/// The microphone dictation hears. An app that already has one open lends it: a second engine beside a
/// voice-processed microphone hears only its raw, very quiet channels.
public struct DictationInput {
    /// Starts hearing and returns what stops it.
    public var open: (_ hear: @escaping (AVAudioPCMBuffer) -> Void, _ failed: @escaping @Sendable (Error) -> Void) -> () -> Void

    public init(open: @escaping (@escaping (AVAudioPCMBuffer) -> Void, @escaping @Sendable (Error) -> Void) -> () -> Void) {
        self.open = open
    }
}

/// ONE canonical lossless on-device voice dictation controller shared across macOS apps.
/// Features: continuous `AVAudioEngine` tap + 12-band real-time voice spectrum + lossless
/// `VoiceTranscriptAccumulator` + proactive 45-second segment rotation + `onAutoCommit` rescue.
@MainActor
public class LosslessVoiceDictationController: ObservableObject {
    @Published public var isListening: Bool = false
    @Published public var partialText: String = ""
    @Published public var audioLevel: Double = 0.0
    @Published public var audioBands: [Double] = Array(repeating: 0.0, count: 12)
    @Published public var errorText: String? = nil

    public var onAutoCommit: ((String) -> Void)? = nil

    /// Set once by an app that lends its own microphone; otherwise dictation opens one.
    public static var lentInput: DictationInput?
    private var closeLentInput: (() -> Void)?
    private lazy var audioEngine = AVAudioEngine()
    private let requestBox = ActiveSpeechRequestBox()
    private var recognitionTask: SFSpeechRecognitionTask?
    private let recognizer = SFSpeechRecognizer(locale: Locale.current)
    private var accumulator = VoiceTranscriptAccumulator()
    private var taskGeneration: Int = 0
    private var consecutiveErrorRotations: Int = 0
    private var rotateTimerTask: Task<Void, Never>? = nil

    /// Counts every start and every end.
    private var starts = 0

    public init() {}

    deinit { closeLentInput?() }

    public func start() {
        guard !isListening else { return }
        errorText = nil
        accumulator.reset()
        partialText = ""
        consecutiveErrorRotations = 0

        starts += 1
        let mine = starts
        Self.asksMac { [weak self] problem in
            guard let self, self.starts == mine else { return }  // it ended before it began
            if let problem { self.errorText = problem } else { self.beginCapture() }
        }
    }

    /// Asks macOS whether the app may hear and write down. Answers with what is wrong, or nil.
    public static var asksMac: (_ answer: @escaping @MainActor @Sendable (String?) -> Void) -> Void = { answer in
        SFSpeechRecognizer.requestAuthorization { status in
            guard status == .authorized else {
                Task { @MainActor in answer("Allow Speech Recognition in System Settings to dictate.") }
                return
            }
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                Task { @MainActor in answer(granted ? nil : "Allow Microphone access in System Settings to dictate.") }
            }
        }
    }

    private func beginCapture() {
        stopInternal(clearPartial: true)
        guard let recognizer, recognizer.isAvailable else {
            errorText = "Speech recognition unavailable right now."
            return
        }

        let box = self.requestBox
        let hear: (AVAudioPCMBuffer) -> Void = { [weak self] buffer in
            box.append(buffer)
            guard let heard = DictationLevel.measure(buffer) else { return }
            Task { @MainActor [weak self] in
                guard let self, self.isListening else { return }
                let atk: Double = heard.level > self.audioLevel ? 0.52 : 0.22
                self.audioLevel = self.audioLevel * (1.0 - atk) + heard.level * atk
                self.audioBands = zip(self.audioBands, heard.bands).map { old, new in
                    let bAtk: Double = new > old ? 0.55 : 0.24
                    return old * (1.0 - bAtk) + new * bAtk
                }
            }
        }

        if let lent = Self.lentInput {
            isListening = true
            closeLentInput = lent.open(hear) { [weak self] _ in
                Task { @MainActor [weak self] in self?.microphoneFailed() }
            }
        } else {
            let inputNode = audioEngine.inputNode
            inputNode.removeTap(onBus: 0)
            inputNode.installTap(onBus: 0, bufferSize: 1024, format: inputNode.outputFormat(forBus: 0)) { buffer, _ in hear(buffer) }
            audioEngine.prepare()
            do {
                try audioEngine.start()
                isListening = true
            } catch {
                return microphoneFailed()
            }
        }

        startRecognitionSegment()
    }

    private func microphoneFailed() {
        errorText = "Could not start microphone."
        stopInternal(clearPartial: true)
    }

    private func startRecognitionSegment() {
        guard isListening, let recognizer, recognizer.isAvailable else { return }
        rotateTimerTask?.cancel()
        rotateTimerTask = nil

        taskGeneration += 1
        let gen = taskGeneration

        let prevTask = recognitionTask
        recognitionTask = nil
        requestBox.endAndClear()
        prevTask?.cancel()

        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        if recognizer.supportsOnDeviceRecognition {
            req.requiresOnDeviceRecognition = true
        }
        requestBox.set(req)

        rotateTimerTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 45_000_000_000)
            guard !Task.isCancelled, let self, self.isListening, self.taskGeneration == gen else { return }
            self.accumulator.commitCurrentPeakIfNeeded()
            self.partialText = self.accumulator.combinedText
            self.startRecognitionSegment()
        }

        recognitionTask = recognizer.recognitionTask(with: req) { [weak self] result, error in
            Task { @MainActor [weak self] in
                guard let self, self.isListening, self.taskGeneration == gen else { return }

                if let result {
                    self.consecutiveErrorRotations = 0
                    self.partialText = self.accumulator.ingest(
                        result.bestTranscription.formattedString,
                        isFinal: result.isFinal
                    )
                    if result.isFinal {
                        if self.isListening {
                            self.startRecognitionSegment()
                        }
                        return
                    }
                }

                if error != nil && self.isListening {
                    self.accumulator.commitCurrentPeakIfNeeded()
                    self.partialText = self.accumulator.combinedText
                    if self.consecutiveErrorRotations < 3 {
                        self.consecutiveErrorRotations += 1
                        self.startRecognitionSegment()
                    } else {
                        let rescued = self.partialText.trimmingCharacters(in: .whitespacesAndNewlines)
                        self.stopInternal(clearPartial: true)
                        if !rescued.isEmpty {
                            self.onAutoCommit?(rescued)
                        }
                    }
                }
            }
        }
    }

    public func cancel() {
        stopInternal(clearPartial: true)
    }

    public func finishAndCommit() -> String {
        accumulator.commitCurrentPeakIfNeeded()
        partialText = accumulator.combinedText
        let committed = partialText.trimmingCharacters(in: .whitespacesAndNewlines)
        stopInternal(clearPartial: true)
        return committed
    }

    private func stopInternal(clearPartial: Bool) {
        taskGeneration += 1
        starts += 1
        rotateTimerTask?.cancel()
        rotateTimerTask = nil
        closeLentInput?()
        closeLentInput = nil
        if Self.lentInput == nil {
            if audioEngine.isRunning { audioEngine.stop() }
            audioEngine.inputNode.removeTap(onBus: 0)
        }
        requestBox.endAndClear()
        recognitionTask?.cancel()
        recognitionTask = nil
        isListening = false
        audioLevel = 0
        audioBands = Array(repeating: 0.0, count: 12)
        if clearPartial {
            accumulator.reset()
            partialText = ""
        }
    }
}
