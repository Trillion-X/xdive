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

/// ONE canonical lossless on-device voice dictation controller shared across macOS apps.
/// Features: continuous `AVAudioEngine` tap + 12-band real-time voice spectrum + lossless
/// `VoiceTranscriptAccumulator` + proactive 45-second segment rotation + `onAutoCommit` rescue.
@MainActor
public final class LosslessVoiceDictationController: ObservableObject {
    @Published public var isListening: Bool = false
    @Published public var partialText: String = ""
    @Published public var audioLevel: Double = 0.0
    @Published public var audioBands: [Double] = Array(repeating: 0.0, count: 12)
    @Published public var errorText: String? = nil

    public var onAutoCommit: ((String) -> Void)? = nil

    private let audioEngine = AVAudioEngine()
    private let requestBox = ActiveSpeechRequestBox()
    private var recognitionTask: SFSpeechRecognitionTask?
    private let recognizer = SFSpeechRecognizer(locale: Locale.current)
    private var accumulator = VoiceTranscriptAccumulator()
    private var taskGeneration: Int = 0
    private var consecutiveErrorRotations: Int = 0
    private var rotateTimerTask: Task<Void, Never>? = nil

    public init() {}

    public func start() {
        guard !isListening else { return }
        errorText = nil
        accumulator.reset()
        partialText = ""
        consecutiveErrorRotations = 0

        SFSpeechRecognizer.requestAuthorization { [weak self] status in
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard status == .authorized else {
                    self.errorText = "Allow Speech Recognition in System Settings to dictate."
                    return
                }
                AVCaptureDevice.requestAccess(for: .audio) { granted in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        guard granted else {
                            self.errorText = "Allow Microphone access in System Settings to dictate."
                            return
                        }
                        self.beginCapture()
                    }
                }
            }
        }
    }

    private func beginCapture() {
        stopInternal(clearPartial: true)
        guard let recognizer, recognizer.isAvailable else {
            errorText = "Speech recognition unavailable right now."
            return
        }

        let inputNode = audioEngine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        let box = self.requestBox
        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            box.append(buffer)
            if let ch = buffer.floatChannelData?[0] {
                let n = Int(buffer.frameLength)
                if n >= 12 {
                    var sum: Float = 0
                    var nextBands = [Double](repeating: 0, count: 12)
                    let chunk = max(1, n / 12)
                    for b in 0..<12 {
                        let start = b * chunk
                        let end = min(n, start + chunk)
                        var bSum: Float = 0
                        var diffSum: Float = 0
                        var prev: Float = ch[start]
                        for i in start..<end {
                            let s = ch[i]
                            bSum += s * s
                            diffSum += abs(s - prev)
                            prev = s
                            sum += s * s
                        }
                        let cnt = Float(max(1, end - start))
                        let bRms = sqrt(bSum / cnt)
                        let zcrBoost = min(0.35, Double(diffSum / cnt) * 1.4)
                        nextBands[b] = min(1.0, max(0.0, Double(bRms) * 10.5 + zcrBoost * Double(b) / 12.0))
                    }
                    let rms = sqrt(sum / Float(n))
                    let scaled = min(1.0, max(0.0, Double(rms) * 10.0))
                    Task { @MainActor [weak self] in
                        guard let self, self.isListening else { return }
                        let atk: Double = scaled > self.audioLevel ? 0.52 : 0.22
                        self.audioLevel = self.audioLevel * (1.0 - atk) + scaled * atk
                        for i in 0..<12 {
                            let bAtk: Double = nextBands[i] > self.audioBands[i] ? 0.55 : 0.24
                            self.audioBands[i] = self.audioBands[i] * (1.0 - bAtk) + nextBands[i] * bAtk
                        }
                    }
                }
            }
        }

        audioEngine.prepare()
        do {
            try audioEngine.start()
            isListening = true
        } catch {
            errorText = "Could not start microphone."
            stopInternal(clearPartial: true)
            return
        }

        startRecognitionSegment()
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
        rotateTimerTask?.cancel()
        rotateTimerTask = nil
        if audioEngine.isRunning {
            audioEngine.stop()
        }
        audioEngine.inputNode.removeTap(onBus: 0)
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
