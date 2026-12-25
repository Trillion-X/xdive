import Combine
import Foundation
#if os(iOS)
import AVFoundation
import Speech
#endif

/// Real microphone capture and live speech-to-text engine for `XdiveRoomKit`.
/// On iOS uses `AVAudioEngine` + `SFSpeechRecognizer` with live RMS energy metering
/// and 1.8 s post-speech silence auto-submit. Compiles as a lightweight stub on macOS/watchOS.
@MainActor
public final class VoiceCaptureEngine: ObservableObject {
    @Published public private(set) var isListening: Bool = false
    @Published public private(set) var liveTranscript: String = ""
    @Published public private(set) var voiceLevel: Double = 0.0
    @Published public private(set) var permissionError: String?

    private var onPartialTranscript: ((String) -> Void)?
    private var onFinalTranscript: ((String) -> Void)?
    private var isContinuousMode: Bool = false
    private var silenceTask: Task<Void, Never>?
    private var hasSubmittedCurrentUtterance: Bool = false
    private var lastRecognizedText: String = ""

    #if os(iOS)
    private final class ActiveRequestBox: @unchecked Sendable {
        private let lock = NSLock()
        private var current: SFSpeechAudioBufferRecognitionRequest?

        func set(_ request: SFSpeechAudioBufferRecognitionRequest?) {
            lock.lock()
            current = request
            lock.unlock()
        }

        func append(_ buffer: AVAudioPCMBuffer) {
            lock.lock()
            let req = current
            lock.unlock()
            req?.append(buffer)
        }
    }

    private let audioEngine = AVAudioEngine()
    private let activeRequestBox = ActiveRequestBox()
    private var speechRecognizer: SFSpeechRecognizer?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var tapInstalled: Bool = false
    #endif

    public init() {}

    /// Starts live microphone listening and transcription, invoking `onFinalTranscript`
    /// once after 1.8 s of silence following speech or when `stopListening()` is called.
    public func startListening(onFinalTranscript: @escaping (String) -> Void) {
        permissionError = nil
        #if os(iOS)
        if isListening {
            stopListening()
        }
        self.isContinuousMode = false
        self.onPartialTranscript = nil
        self.onFinalTranscript = onFinalTranscript
        self.liveTranscript = ""
        self.lastRecognizedText = ""
        self.voiceLevel = 0.0
        self.hasSubmittedCurrentUtterance = false

        Task { @MainActor [weak self] in
            guard let self else { return }
            let micGranted = await Self.requestMicrophonePermission()
            guard micGranted else {
                self.permissionError = "Microphone access is turned off. Enable it in Settings to talk live."
                self.onFinalTranscript = nil
                return
            }

            let speechStatus = await Self.requestSpeechPermission()
            guard speechStatus == .authorized else {
                self.permissionError = "Speech recognition access is turned off. Enable it in Settings to transcribe live."
                self.onFinalTranscript = nil
                return
            }

            self.beginAudioSessionAndRecognition()
        }
        #else
        self.onFinalTranscript = onFinalTranscript
        self.permissionError = "Live voice capture is available on iPhone."
        #endif
    }

    /// Starts continuous background-capable listening for standalone on-device phone control.
    /// Keeps `AVAudioEngine` active across app switches so spoken instructions and interrupts
    /// ("stop", "home", "scroll down") work hands-free while another app is in front.
    public func startContinuousListening(
        onPartial: @escaping (String) -> Void,
        onUtterance: @escaping (String) -> Void
    ) {
        permissionError = nil
        #if os(iOS)
        if isListening {
            cancelListening()
        }
        self.isContinuousMode = true
        self.onPartialTranscript = onPartial
        self.onFinalTranscript = onUtterance
        self.liveTranscript = ""
        self.lastRecognizedText = ""
        self.voiceLevel = 0.0
        self.hasSubmittedCurrentUtterance = false

        Task { @MainActor [weak self] in
            guard let self else { return }
            let micGranted = await Self.requestMicrophonePermission()
            guard micGranted else {
                self.permissionError = "Microphone access is turned off. Enable it in Settings to talk live."
                self.isContinuousMode = false
                self.onPartialTranscript = nil
                self.onFinalTranscript = nil
                return
            }

            let speechStatus = await Self.requestSpeechPermission()
            guard speechStatus == .authorized else {
                self.permissionError = "Speech recognition access is turned off. Enable it in Settings to transcribe live."
                self.isContinuousMode = false
                self.onPartialTranscript = nil
                self.onFinalTranscript = nil
                return
            }

            self.beginAudioSessionAndRecognition()
        }
        #else
        self.onPartialTranscript = onPartial
        self.onFinalTranscript = onUtterance
        self.permissionError = "Live voice capture is available on iPhone."
        #endif
    }

    /// Stops live listening, submits any non-empty transcript once, and cleanly deactivates audio.
    public func stopListening() {
        #if os(iOS)
        finalizeUtteranceAndTeardown(emitTranscript: true)
        #else
        silenceTask?.cancel()
        silenceTask = nil
        isListening = false
        voiceLevel = 0.0
        onFinalTranscript = nil
        #endif
    }

    /// Cancels listening without submitting the partial transcript.
    public func cancelListening() {
        #if os(iOS)
        finalizeUtteranceAndTeardown(emitTranscript: false)
        #else
        silenceTask?.cancel()
        silenceTask = nil
        isListening = false
        voiceLevel = 0.0
        liveTranscript = ""
        onFinalTranscript = nil
        #endif
    }

    public func clearTranscript() {
        liveTranscript = ""
    }

    public func clearError() {
        permissionError = nil
    }

    #if os(iOS)
    private static func requestMicrophonePermission() async -> Bool {
        await withCheckedContinuation { continuation in
            AVAudioApplication.requestRecordPermission { granted in
                continuation.resume(returning: granted)
            }
        }
    }

    private static func requestSpeechPermission() async -> SFSpeechRecognizerAuthorizationStatus {
        await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status)
            }
        }
    }

    private func beginAudioSessionAndRecognition() {
        guard let recognizer = SFSpeechRecognizer(locale: Locale.current) ?? SFSpeechRecognizer(locale: Locale(identifier: "en-US")),
              recognizer.isAvailable else {
            permissionError = "Speech recognition is unavailable right now."
            onFinalTranscript = nil
            return
        }
        self.speechRecognizer = recognizer

        let session = AVAudioSession.sharedInstance()
        do {
            var options: AVAudioSession.CategoryOptions = [.defaultToSpeaker, .allowBluetoothHFP]
            if isContinuousMode {
                options.insert(.mixWithOthers)
            }
            try session.setCategory(
                .playAndRecord,
                mode: .measurement,
                options: options
            )
            try session.setActive(true, options: .notifyOthersOnDeactivation)
        } catch {
            permissionError = "Could not start the microphone: \(error.localizedDescription)"
            isContinuousMode = false
            onPartialTranscript = nil
            onFinalTranscript = nil
            return
        }

        let inputNode = audioEngine.inputNode
        let inputFormat = inputNode.outputFormat(forBus: 0)
        // installTap ends the app when the hardware has no format, whatever the node says.
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0, inputNode.inputFormat(forBus: 0).sampleRate > 0 else {
            permissionError = "No active microphone input was found on this device."
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
            isContinuousMode = false
            onPartialTranscript = nil
            onFinalTranscript = nil
            return
        }

        if tapInstalled {
            inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }

        let box = activeRequestBox
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: inputFormat) { [weak self] buffer, _ in
            box.append(buffer)
            let level = Self.computeNormalizedRMS(from: buffer)
            Task { @MainActor [weak self] in
                guard let self, self.isListening else { return }
                self.voiceLevel = self.voiceLevel * 0.45 + level * 0.55
            }
        }
        tapInstalled = true

        audioEngine.prepare()
        do {
            try audioEngine.start()
        } catch {
            if tapInstalled {
                inputNode.removeTap(onBus: 0)
                tapInstalled = false
            }
            activeRequestBox.set(nil)
            recognitionRequest = nil
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
            permissionError = "Could not start audio capture: \(error.localizedDescription)"
            isContinuousMode = false
            onPartialTranscript = nil
            onFinalTranscript = nil
            return
        }

        isListening = true
        startRecognitionCycle(with: recognizer)
    }

    private func startRecognitionCycle(with recognizer: SFSpeechRecognizer) {
        activeRequestBox.set(nil)
        recognitionRequest?.endAudio()
        recognitionTask?.cancel()
        recognitionRequest = nil
        recognitionTask = nil

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        self.recognitionRequest = request
        self.activeRequestBox.set(request)
        self.lastRecognizedText = ""
        self.hasSubmittedCurrentUtterance = false

        recognitionTask = recognizer.recognitionTask(with: request) { [weak self, weak request] result, error in
            Task { @MainActor [weak self] in
                guard let self, self.recognitionRequest === request, self.isListening else { return }
                if let result {
                    let text = result.bestTranscription.formattedString.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty {
                        self.liveTranscript = text
                        if text != self.lastRecognizedText {
                            self.lastRecognizedText = text
                            self.onPartialTranscript?(text)
                        }
                        self.resetSilenceTimer()
                    }
                    if result.isFinal {
                        if self.isContinuousMode {
                            self.commitContinuousUtteranceAndRecycle()
                        } else {
                            self.finalizeUtteranceAndTeardown(emitTranscript: true)
                        }
                        return
                    }
                }
                if error != nil, self.isListening {
                    if self.isContinuousMode {
                        self.commitContinuousUtteranceAndRecycle()
                    } else {
                        self.finalizeUtteranceAndTeardown(emitTranscript: true)
                    }
                }
            }
        }
    }

    private func resetSilenceTimer() {
        silenceTask?.cancel()
        let silenceNs: UInt64 = isContinuousMode ? 1_150_000_000 : 1_800_000_000
        silenceTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: silenceNs)
            } catch {
                return
            }
            guard let self, self.isListening else { return }
            if self.isContinuousMode {
                self.commitContinuousUtteranceAndRecycle()
            } else {
                self.finalizeUtteranceAndTeardown(emitTranscript: true)
            }
        }
    }

    private func commitContinuousUtteranceAndRecycle() {
        silenceTask?.cancel()
        silenceTask = nil
        let finalText = liveTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        if !hasSubmittedCurrentUtterance, !finalText.isEmpty {
            hasSubmittedCurrentUtterance = true
            liveTranscript = ""
            lastRecognizedText = ""
            onFinalTranscript?(finalText)
        }
        guard isListening, isContinuousMode, let recognizer = speechRecognizer else { return }
        startRecognitionCycle(with: recognizer)
    }

    private func finalizeUtteranceAndTeardown(emitTranscript: Bool) {
        silenceTask?.cancel()
        silenceTask = nil

        let callback = onFinalTranscript
        let finalText = liveTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        let shouldEmit = emitTranscript && !hasSubmittedCurrentUtterance && !finalText.isEmpty
        if shouldEmit {
            hasSubmittedCurrentUtterance = true
        }
        isContinuousMode = false
        onPartialTranscript = nil
        onFinalTranscript = nil

        if audioEngine.isRunning {
            audioEngine.stop()
        }
        if tapInstalled {
            audioEngine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }

        activeRequestBox.set(nil)
        recognitionRequest?.endAudio()
        recognitionRequest = nil
        recognitionTask?.cancel()
        recognitionTask = nil

        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)

        isListening = false
        voiceLevel = 0.0

        if shouldEmit {
            callback?(finalText)
        }
    }

    private nonisolated static func computeNormalizedRMS(from buffer: AVAudioPCMBuffer) -> Double {
        let frameCount = Int(buffer.frameLength)
        guard frameCount > 0, let channelData = buffer.floatChannelData?[0] else { return 0.0 }
        var sum: Float = 0.0
        for idx in 0..<frameCount {
            let sample = channelData[idx]
            sum += sample * sample
        }
        let rms = Double(sqrtf(sum / Float(frameCount)))
        // Map typical spoken RMS (~0.015–0.22) cleanly onto 0.0...1.0 for the orb ring.
        return min(max((rms - 0.012) * 5.2, 0.0), 1.0)
    }
    #endif
}
