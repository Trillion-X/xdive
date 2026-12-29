import AVFoundation
import Foundation
import Speech

/// While the mic is paused, listens on this device for a resume phrase (lead decision D5). Apple's on-device
/// recognizer only (requiresOnDeviceRecognition): no audio leaves the app, and no frame goes to the brain.
/// The phrases are the brain's data (hearing.json mic.resume_phrases, sent in mic.state); none is written here.
public final class ResumeSpotter {
    /// Returns the first phrase in `phrases` that appears in `text` as whole words, in order:
    /// `"Resume, xdive."` matches `"resume xdive"`.
    public static func matchedPhrase(in text: String, phrases: [String]) -> String? {
        let heard = words(text)
        return phrases.first { phrase in
            let want = words(phrase)
            guard !want.isEmpty, want.count <= heard.count else { return false }
            return (0...(heard.count - want.count)).contains { heard[$0..<$0 + want.count].elementsEqual(want) }
        }
    }

    /// True when `text` contains one of `phrases` as whole words, in order: "Resume, xdive." matches "resume xdive".
    public static func matches(_ text: String, phrases: [String]) -> Bool {
        matchedPhrase(in: text, phrases: phrases) != nil
    }

    static func words(_ text: String) -> [String] {
        text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }

    /// Fired once, on the main queue, when a resume phrase is heard.
    public var onMatch: (() -> Void)?
    /// Fired once, on the main queue, with the exact configured resume phrase that matched
    /// so multi-operation triggers bound to that phrase can dispatch all sibling actions.
    public var onMatchPhrase: ((String) -> Void)?
    private var locale: Locale
    private var recognizer: SFSpeechRecognizer?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var phrases: [String] = []

    /// Whether macOS lets this app hear words. Only looked at here, never asked for.
    var isAllowed: () -> Bool = { SFSpeechRecognizer.authorizationStatus() == .authorized }

    public init(locale: Locale = .current) {
        self.locale = locale
    }

    public var listening: Bool { request != nil }

    /// Starts listening for user-configured `unmute_mic` `phrases` on this device, where macOS allows it already.
    /// Stops any active recognizer and stays completely dormant when `phrases` is empty (`[]`).
    public func start(phrases: [String], locale: Locale? = nil) {
        let cleaned = phrases.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        if cleaned.isEmpty {
            stop()
            self.phrases = []
            return
        }
        let localeChanged = locale != nil && locale != self.locale
        if request != nil {
            if self.phrases == cleaned && !localeChanged {
                return
            }
            stop()
        }
        if let locale {
            self.locale = locale
            self.recognizer = nil
        }
        self.phrases = cleaned
        guard isAllowed() else { return }
        let activeRecognizer = self.recognizer ?? SFSpeechRecognizer(locale: self.locale) ?? SFSpeechRecognizer()
        self.recognizer = activeRecognizer
        guard let activeRecognizer, activeRecognizer.supportsOnDeviceRecognition else { return }
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.requiresOnDeviceRecognition = true
        req.shouldReportPartialResults = true
        request = req
        task = activeRecognizer.recognitionTask(with: req) { [weak self] result, error in
            guard let self else { return }
            if let text = result?.bestTranscription.formattedString,
               let matched = Self.matchedPhrase(in: text, phrases: self.phrases) {
                DispatchQueue.main.async {
                    self.stop()
                    self.onMatchPhrase?(matched)
                    self.onMatch?()
                }
                return
            }
            // A recognition task ends on its own after about a minute: a new one carries on while still listening.
            if error != nil || result?.isFinal == true {
                DispatchQueue.main.async { if self.listening { self.restart() } }
            }
        }
    }

    /// Feeds one chunk of 16-bit mono PCM at 24 kHz (the mic's wire format). Nothing is kept.
    public func feed(_ pcm: Data) {
        guard let request, pcm.count >= 2 else { return }
        let frames = AVAudioFrameCount(pcm.count / 2)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: SpotterFormat.format, frameCapacity: frames) else { return }
        buffer.frameLength = frames
        pcm.withUnsafeBytes { raw in
            guard let dst = buffer.int16ChannelData?[0] else { return }
            for i in 0..<Int(frames) { dst[i] = Int16(littleEndian: raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self)) }
        }
        request.append(buffer)
    }

    public func stop() {
        request?.endAudio()
        task?.cancel()
        request = nil
        task = nil
    }

    private func restart() {
        stop()
        start(phrases: phrases)
    }
}

/// The mic's wire format: 16-bit mono PCM at 24 kHz (Audio.swift outputFormat).
enum SpotterFormat {
    static let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 24_000, channels: 1, interleaved: true)!
}
