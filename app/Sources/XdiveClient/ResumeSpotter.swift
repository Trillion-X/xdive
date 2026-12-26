import AVFoundation
import Foundation
import Speech

/// While the mic is paused, listens on this device for a resume phrase (lead decision D5). Apple's on-device
/// recognizer only (requiresOnDeviceRecognition): no audio leaves the app, and no frame goes to the brain.
/// The phrases are the brain's data (hearing.json mic.resume_phrases, sent in mic.state); none is written here.
public final class ResumeSpotter {
    /// True when `text` contains one of `phrases` as whole words, in order: "Resume, xdive." matches "resume xdive".
    public static func matches(_ text: String, phrases: [String]) -> Bool {
        let heard = words(text)
        return phrases.contains { phrase in
            let want = words(phrase)
            guard !want.isEmpty, want.count <= heard.count else { return false }
            return (0...(heard.count - want.count)).contains { heard[$0..<$0 + want.count].elementsEqual(want) }
        }
    }

    static func words(_ text: String) -> [String] {
        text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }

    /// Fired once, on the main queue, when a resume phrase is heard.
    public var onMatch: (() -> Void)?
    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var phrases: [String] = []

    /// Whether macOS lets this app hear words. Only looked at here, never asked for.
    var isAllowed: () -> Bool = { SFSpeechRecognizer.authorizationStatus() == .authorized }

    public init() {}

    public var listening: Bool { request != nil }

    /// Starts listening for `phrases` on this device, where macOS allows it already. Whoever has just switched the microphone off isn't
    /// asked whether xdive may listen: the menu and the button switch it on again as well.
    public func start(phrases: [String]) {
        guard request == nil, !phrases.isEmpty, isAllowed() else { return }
        self.phrases = phrases
        guard let recognizer, recognizer.supportsOnDeviceRecognition else { return }
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.requiresOnDeviceRecognition = true
        req.shouldReportPartialResults = true
        request = req
        task = recognizer.recognitionTask(with: req) { [weak self] result, error in
            guard let self else { return }
            if let text = result?.bestTranscription.formattedString, Self.matches(text, phrases: self.phrases) {
                DispatchQueue.main.async {
                    self.stop()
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
