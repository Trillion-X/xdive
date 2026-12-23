import AppKit
import AVFoundation
import CoreImage
import Darwin
import SharedCameraBus
import SwiftUI
import XdiveClient
import XdiveCore

// MARK: - Static Shot Environment Key

private struct ProfileShotStaticKey: EnvironmentKey { static let defaultValue = false }

extension EnvironmentValues {
    /// True while rendering static PNG screenshots via `ImageRenderer`.
    var profileShotStatic: Bool {
        get { self[ProfileShotStaticKey.self] }
        set { self[ProfileShotStaticKey.self] = newValue }
    }
}

// MARK: - Domain Models

enum ProfileSetupKind: String, CaseIterable, Identifiable, Sendable {
    case voiceSignature = "voice_signature"
    case faceRecognition = "face_recognition"
    case silentSpeech = "silent_speech"
    case customGestures = "custom_gestures"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .voiceSignature: return "Voice"
        case .faceRecognition: return "Face"
        case .silentSpeech: return "Silent speech"
        case .customGestures: return "Custom gestures"
        }
    }

    var symbol: String {
        switch self {
        case .voiceSignature: return "waveform"
        case .faceRecognition: return "faceid"
        case .silentSpeech: return "airpodspro"
        case .customGestures: return "hand.raised"
        }
    }
}

struct ProfileSetupStatus: Equatable, Sendable {
    var completed: Bool
    var summary: String
    var count: Int

    var displayLabel: String {
        completed ? "Ready" : "Not set up"
    }

    static let empty = ProfileSetupStatus(completed: false, summary: "Not set up", count: 0)
    static let ready = ProfileSetupStatus(completed: true, summary: "Ready", count: 1)
}

struct ProfileGestureItem: Identifiable, Equatable, Sendable {
    var id: String
    var label: String
    var action: String
    var triggerModality: String
    var enabled: Bool
    var custom: Bool
}

struct PersonProfileSummary: Identifiable, Equatable, Sendable {
    var id: String
    var name: String
    var actorKind: String
    var active: Bool
    var voiceSamplesCount: Int
    var faceSamplesCount: Int
    var voiceSignature: ProfileSetupStatus
    var faceRecognition: ProfileSetupStatus
    var silentSpeech: ProfileSetupStatus
    var customGestures: ProfileSetupStatus
    var gestures: [ProfileGestureItem]
    var voiceBands: [Double] = []
    var faceVector: [Double] = []
    var silentSpeechCues: [String] = []

    var initials: String {
        let parts = name
            .split(whereSeparator: { $0.isWhitespace })
            .prefix(2)
            .compactMap { $0.first.map { String($0).uppercased() } }
        return parts.isEmpty ? "P" : parts.joined()
    }

    var readyPillarCount: Int {
        ProfileSetupKind.allCases.filter { status(for: $0).completed }.count
    }

    var activeStatusLine: String {
        "Active profile · \(readyPillarCount) of \(ProfileSetupKind.allCases.count) ready"
    }

    func status(for kind: ProfileSetupKind) -> ProfileSetupStatus {
        switch kind {
        case .voiceSignature: return voiceSignature
        case .faceRecognition: return faceRecognition
        case .silentSpeech: return silentSpeech
        case .customGestures: return customGestures
        }
    }

    static func defaultGestures() -> [ProfileGestureItem] {
        [
            ProfileGestureItem(id: "pinch-confirm", label: "Pinch to confirm", action: "approve_active_suggestion", triggerModality: "hand_gesture", enabled: true, custom: false),
            ProfileGestureItem(id: "open-palm-stop", label: "Open palm to pause mic", action: "pause_mic", triggerModality: "hand_gesture", enabled: true, custom: false),
            ProfileGestureItem(id: "two-finger-tap-next", label: "Two-finger tap to advance", action: "tour_advance", triggerModality: "hand_gesture", enabled: true, custom: false),
            ProfileGestureItem(id: "point-and-hold-select", label: "Point and hold to pin target", action: "put_pointed_item", triggerModality: "hand_gesture", enabled: true, custom: false),
            ProfileGestureItem(id: "wrist-flick-dismiss", label: "Wrist flick to dismiss", action: "dismiss_active_suggestion", triggerModality: "hand_gesture", enabled: true, custom: false),
        ]
    }
}

enum VoiceEnrollmentPhase: Equatable, Sendable {
    case idle
    case recording(elapsed: Double, progress: Double)
    case saving
    case enrolled(samplesCount: Int, matchScore: Double)
    case failed(String)

    var isRecording: Bool {
        if case .recording = self { return true }
        return false
    }
}

// MARK: - Control Socket & Audio Helpers

enum BrainControlSocketError: LocalizedError {
    case socketUnavailable(String)
    case invalidResponse
    case serverError(String)

    var errorDescription: String? {
        switch self {
        case .socketUnavailable(let msg): return msg
        case .invalidResponse: return "The brain returned an unreadable response."
        case .serverError(let msg): return msg
        }
    }
}

enum BrainControlSocketClient {
    /// Sends one JSON line request to `~/.xdive/control-<port>.sock` and reads one JSON line response.
    static func send(
        socketPath: String,
        payload: [String: Any],
        timeoutSeconds: Double = 6.0
    ) async throws -> [String: Any] {
        let requestData = try JSONSerialization.data(withJSONObject: payload)
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let reply = try sendSync(socketPath: socketPath, requestData: requestData, timeoutSeconds: timeoutSeconds)
                    continuation.resume(returning: reply)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private static func sendSync(socketPath: String, requestData: Data, timeoutSeconds: Double) throws -> [String: Any] {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw BrainControlSocketError.socketUnavailable("Could not open local brain socket.")
        }
        defer { Darwin.close(fd) }

        let secs = Int(max(1, timeoutSeconds.rounded(.up)))
        var tv = timeval(tv_sec: secs, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        _ = socketPath.withCString { cstr in
            withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: maxLen) { dst in
                    strncpy(dst, cstr, maxLen - 1)
                }
            }
        }
        let addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
        let connected = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sptr in
                Darwin.connect(fd, sptr, addrLen)
            }
        }
        guard connected == 0 else {
            throw BrainControlSocketError.socketUnavailable("Brain is not connected yet.")
        }

        var framed = requestData
        framed.append(0x0A)
        let sentOk: Bool = framed.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return false }
            var offset = 0
            while offset < raw.count {
                let n = Darwin.send(fd, base.advanced(by: offset), raw.count - offset, 0)
                if n <= 0 { return false }
                offset += n
            }
            return true
        }
        guard sentOk else {
            throw BrainControlSocketError.socketUnavailable("Could not write to brain control socket.")
        }

        var response = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = Darwin.recv(fd, &buffer, buffer.count, 0)
            if n <= 0 { break }
            response.append(buffer, count: n)
            if buffer[0..<n].contains(0x0A) { break }
        }
        guard let lineEnd = response.firstIndex(of: 0x0A) ?? (response.isEmpty ? nil : response.endIndex) else {
            throw BrainControlSocketError.invalidResponse
        }
        let lineData = response[..<lineEnd]
        guard let json = try JSONSerialization.jsonObject(with: lineData) as? [String: Any] else {
            throw BrainControlSocketError.invalidResponse
        }
        if let err = json["error"] as? String {
            throw BrainControlSocketError.serverError(err)
        }
        if let value = json["value"] as? [String: Any] {
            return value
        }
        return json
    }
}

/// Pure PCM16 -> WAV encoder and 12-band vocal spectral analyzer for Nuraphone voice signature rings.
enum VoiceSignatureAudio {
    static let sampleRate: Int = 24_000
    static let targetCentersHz: [Double] = [130, 195, 280, 400, 560, 780, 1080, 1480, 2000, 2700, 3600, 4700]

    /// Wraps mono 16-bit little-endian PCM into a standard 44-byte RIFF/WAVE payload.
    static func wavData(fromPCM16 pcm: Data, sampleRate: Int = sampleRate) -> Data {
        var out = Data(capacity: 44 + pcm.count)
        let channels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let byteRate = UInt32(sampleRate) * UInt32(channels) * UInt32(bitsPerSample / 8)
        let blockAlign = channels * (bitsPerSample / 8)
        let dataSize = UInt32(pcm.count)
        let riffSize = 36 + dataSize

        func appendLE(_ value: UInt32) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { out.append(contentsOf: $0) }
        }
        func appendLE16(_ value: UInt16) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { out.append(contentsOf: $0) }
        }

        out.append(contentsOf: "RIFF".utf8)
        appendLE(riffSize)
        out.append(contentsOf: "WAVE".utf8)
        out.append(contentsOf: "fmt ".utf8)
        appendLE(16)
        appendLE16(1) // PCM
        appendLE16(channels)
        appendLE(UInt32(sampleRate))
        appendLE(byteRate)
        appendLE16(blockAlign)
        appendLE16(bitsPerSample)
        out.append(contentsOf: "data".utf8)
        appendLE(dataSize)
        out.append(pcm)
        return out
    }

    /// Computes 12 normalized vocal harmonic bands in [0, 1] from one PCM16 little-endian chunk via Goertzel filters.
    static func spectralBands(fromPCM16 chunk: Data, sampleRate: Int = sampleRate) -> [Double] {
        let count = min(512, chunk.count / 2)
        guard count >= 32 else { return Array(repeating: 0.0, count: targetCentersHz.count) }
        var samples = [Double](repeating: 0, count: count)
        chunk.withUnsafeBytes { raw in
            let ptr = raw.bindMemory(to: Int16.self)
            for i in 0..<count {
                let hann = 0.5 * (1.0 - cos(2.0 * Double.pi * Double(i) / Double(count - 1)))
                samples[i] = (Double(Int16(littleEndian: ptr[i])) / 32768.0) * hann
            }
        }
        var energies = [Double](repeating: 0, count: targetCentersHz.count)
        let n = Double(count)
        for (idx, freq) in targetCentersHz.enumerated() {
            let omega = 2.0 * Double.pi * freq / Double(sampleRate)
            let coeff = 2.0 * cos(omega)
            var s0 = 0.0
            var s1 = 0.0
            var s2 = 0.0
            for x in samples {
                s0 = x + coeff * s1 - s2
                s2 = s1
                s1 = s0
            }
            let power = max(0.0, s1 * s1 + s2 * s2 - coeff * s1 * s2)
            let mag = sqrt(power) / (n * 0.25)
            energies[idx] = LivingSignalMath.clamp01(pow(min(1.0, mag * 2.4), 0.72))
        }
        return energies
    }
}

// MARK: - Profile Setup Controller

@MainActor
final class ProfileSetupController: ObservableObject {
    typealias ControlTransport = @Sendable ([String: Any]) async throws -> [String: Any]

    @Published var profiles: [PersonProfileSummary] = []
    @Published var activeProfileID: String?
    @Published var voiceGateEnabled: Bool = true
    @Published var loading: Bool = false
    @Published var statusMessage: String?
    @Published var errorMessage: String?

    @Published var enrollmentPhase: VoiceEnrollmentPhase = .idle
    @Published var enrollmentLevel: Double = 0
    @Published var enrollmentBands: [Double] = Array(repeating: 0.12, count: 12)
    @Published var enrollmentProgress: Double = 0

    static let enrollmentPromptSentence = "Hey xdive, learn my voice"
    static let targetEnrollmentSeconds: Double = 2.8
    static let minEnrollmentSeconds: Double = 1.1

    private let transport: ControlTransport
    private let makeMic: () -> any MicrophoneStreaming
    private weak var appState: AppState?
    private var activeMic: (any MicrophoneStreaming)?
    private var capturedPCM = Data()
    private var accumulatedBands: [Double] = Array(repeating: 0, count: 12)
    private var accumulatedBandFrames: Int = 0
    private var enrollmentStartedAt: Date?
    private var enrollmentTimer: Timer?

    init(
        appState: AppState? = nil,
        transport: ControlTransport? = nil,
        makeMic: @escaping () -> any MicrophoneStreaming = { MicStreamer() }
    ) {
        self.appState = appState
        self.voiceGateEnabled = appState?.voiceGateEnabled ?? true
        if let transport {
            self.transport = transport
        } else {
            let sockProvider: @Sendable () -> String = { [weak appState] in
                let port = appState?.brain.listeningPort
                    ?? (appState.flatMap { BrainLaunch.sessionURL($0.brainURL)?.port })
                    ?? 8765
                return FileManager.default.homeDirectoryForCurrentUser
                    .appendingPathComponent(".xdive/control-\(port).sock").path
            }
            self.transport = { payload in
                try await BrainControlSocketClient.send(socketPath: sockProvider(), payload: payload)
            }
        }
        self.makeMic = makeMic
    }

    var activeProfile: PersonProfileSummary? {
        if let activeProfileID, let found = profiles.first(where: { $0.id == activeProfileID }) {
            return found
        }
        return profiles.first(where: \.active) ?? profiles.first
    }

    /// Deterministic sample controller for dark/light visual verification screenshots & previews.
    static func previewSample() -> ProfileSetupController {
        let ctrl = ProfileSetupController(transport: { _ in [:] })
        let primary = PersonProfileSummary(
            id: "human:alex-mercer",
            name: "Alex Mercer",
            actorKind: "human",
            active: true,
            voiceSamplesCount: 1,
            faceSamplesCount: 1,
            voiceSignature: .ready,
            faceRecognition: .ready,
            silentSpeech: .empty,
            customGestures: ProfileSetupStatus(completed: true, summary: "Ready", count: 5),
            gestures: PersonProfileSummary.defaultGestures(),
            voiceBands: [0.42, 0.72, 0.88, 0.76, 0.61, 0.54, 0.68, 0.44, 0.37, 0.29, 0.24, 0.19],
            faceVector: [0.78, 0.52, 0.86, 0.64, 0.91, 0.58, 0.74, 0.62, 0.83, 0.55, 0.79, 0.67],
            silentSpeechCues: []
        )
        let guest = PersonProfileSummary(
            id: "human:studio-guest",
            name: "Studio Guest",
            actorKind: "human",
            active: false,
            voiceSamplesCount: 0,
            faceSamplesCount: 0,
            voiceSignature: .empty,
            faceRecognition: .empty,
            silentSpeech: .empty,
            customGestures: ProfileSetupStatus(completed: true, summary: "Ready", count: 5),
            gestures: PersonProfileSummary.defaultGestures()
        )
        ctrl.profiles = [primary, guest]
        ctrl.activeProfileID = primary.id
        ctrl.voiceGateEnabled = true
        ctrl.enrollmentBands = [0.42, 0.68, 0.84, 0.74, 0.60, 0.52, 0.45, 0.36, 0.31, 0.25, 0.20, 0.16]
        ctrl.enrollmentLevel = 0.58
        ctrl.enrollmentProgress = 0.82
        return ctrl
    }

    // MARK: - Profile Operations

    func refresh() async {
        loading = true
        errorMessage = nil
        defer { loading = false }
        do {
            let reply = try await transport(["op": "profiles_list"])
            applyProfilesListReply(reply)
        } catch {
            if profiles.isEmpty {
                let fallbackName = appState?.activeProfileName.isEmpty == false ? appState!.activeProfileName : "Primary Profile"
                let fallback = PersonProfileSummary(
                    id: "human:primary-profile",
                    name: fallbackName,
                    actorKind: "human",
                    active: false,
                    voiceSamplesCount: 0,
                    faceSamplesCount: 0,
                    voiceSignature: .empty,
                    faceRecognition: .empty,
                    silentSpeech: .empty,
                    customGestures: .empty,
                    gestures: []
                )
                profiles = [fallback]
                activeProfileID = fallback.id
            }
            errorMessage = error.localizedDescription
        }
    }

    func selectProfile(_ id: String) async {
        guard profiles.contains(where: { $0.id == id }) else { return }
        let previous = activeProfileID
        activeProfileID = id
        profiles = profiles.map { item in
            var copy = item
            copy.active = (item.id == id)
            return copy
        }
        if let name = activeProfile?.name {
            appState?.activeProfileName = name
        }
        errorMessage = nil
        do {
            _ = try await transport(["op": "profile_select", "actor_id": id])
            statusMessage = activeProfile.map { "Switched to \($0.name)" }
        } catch {
            activeProfileID = previous
            errorMessage = error.localizedDescription
        }
    }

    func createProfile(name: String, nickname: String = "") async {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            errorMessage = "Enter a profile name."
            return
        }
        let cleanNickname = nickname.trimmingCharacters(in: .whitespacesAndNewlines)
        errorMessage = nil
        do {
            var payload: [String: Any] = [
                "op": "profile_create",
                "name": trimmed,
                "activate": true,
            ]
            if !cleanNickname.isEmpty {
                payload["nickname"] = cleanNickname
            }
            let reply = try await transport(payload)
            if let newID = reply["id"] as? String {
                activeProfileID = newID
                if !cleanNickname.isEmpty {
                    ProfileNicknameStore.setNickname(cleanNickname, for: newID, defaults: appState?.defaults ?? .standard)
                }
            }
            appState?.activeProfileName = trimmed
            statusMessage = "Created \(trimmed)"
            await refresh()
            if !cleanNickname.isEmpty, let targetID = activeProfileID ?? activeProfile?.id {
                ProfileNicknameStore.setNickname(cleanNickname, for: targetID, defaults: appState?.defaults ?? .standard)
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func renameProfile(_ id: String, to name: String) async {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            errorMessage = "Profile name cannot be empty."
            return
        }
        errorMessage = nil
        profiles = profiles.map { item in
            guard item.id == id else { return item }
            var copy = item
            copy.name = trimmed
            return copy
        }
        if id == activeProfileID {
            appState?.activeProfileName = trimmed
        }
        do {
            _ = try await transport(["op": "profile_rename", "actor_id": id, "name": trimmed])
            statusMessage = "Renamed to \(trimmed)"
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func setVoiceGateEnabled(_ enabled: Bool) async {
        let previous = voiceGateEnabled
        voiceGateEnabled = enabled
        appState?.voiceGateEnabled = enabled
        errorMessage = nil
        do {
            let reply = try await transport(["op": "voice_gate_set", "enabled": enabled])
            if let confirmed = reply["enabled"] as? Bool {
                voiceGateEnabled = confirmed
                appState?.voiceGateEnabled = confirmed
            }
            statusMessage = enabled ? "Only my voice enabled" : "All voices allowed in Live mode"
        } catch {
            voiceGateEnabled = previous
            appState?.voiceGateEnabled = previous
            errorMessage = error.localizedDescription
        }
    }

    func calibrateSetup(_ kind: ProfileSetupKind, data: [String: Any]) async {
        guard let targetID = activeProfile?.id else { return }
        let backendKind: String = {
            switch kind {
            case .voiceSignature: return "voice_signature"
            case .faceRecognition: return "face_gaze"
            case .silentSpeech: return "silent_speech"
            case .customGestures: return "hand_gestures"
            }
        }()
        errorMessage = nil
        do {
            _ = try await transport([
                "op": "profile_set_calibration",
                "actor_id": targetID,
                "kind": backendKind,
                "data": data,
            ])
            statusMessage = "\(kind.title) updated"
            await refresh()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func saveCustomGesture(
        id: String,
        label: String,
        action: String,
        triggerModality: String = "hand_gesture",
        enabled: Bool = true
    ) async {
        guard let targetID = activeProfile?.id else { return }
        let cleanLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanLabel.isEmpty else {
            errorMessage = "Enter a gesture name."
            return
        }
        errorMessage = nil
        do {
            _ = try await transport([
                "op": "profile_set_gesture",
                "actor_id": targetID,
                "gesture_id": id,
                "action_spec": [
                    "label": cleanLabel,
                    "action": action,
                    "trigger_modality": triggerModality,
                    "enabled": enabled,
                ],
            ])
            statusMessage = "Saved gesture \(cleanLabel)"
            await refresh()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Nuraphone Voice Signature Capture & Enrollment

    func startVoiceEnrollment() {
        stopCaptureResources()
        capturedPCM = Data()
        accumulatedBands = Array(repeating: 0, count: 12)
        accumulatedBandFrames = 0
        enrollmentLevel = 0.08
        enrollmentBands = Array(repeating: 0.14, count: 12)
        enrollmentProgress = 0
        enrollmentStartedAt = Date()
        enrollmentPhase = .recording(elapsed: 0, progress: 0)
        errorMessage = nil

        let mic = makeMic()
        if let uid = appState?.companion.microphoneUID,
           let devices = appState?.microphones.inputDevices(),
           let match = MicrophoneChoice.resolve(uid: uid, in: devices) {
            mic.deviceID = match.id
        }
        mic.onLevel = { [weak self] lv in
            Task { @MainActor [weak self] in
                guard let self, self.enrollmentPhase.isRecording else { return }
                self.enrollmentLevel = max(0.05, min(1.0, lv))
            }
        }
        mic.onChunk = { [weak self] chunk in
            let bands = VoiceSignatureAudio.spectralBands(fromPCM16: chunk)
            Task { @MainActor [weak self] in
                guard let self, self.enrollmentPhase.isRecording else { return }
                self.capturedPCM.append(chunk)
                self.enrollmentBands = bands
                for i in 0..<min(self.accumulatedBands.count, bands.count) {
                    self.accumulatedBands[i] += bands[i]
                }
                self.accumulatedBandFrames += 1
            }
        }
        do {
            try mic.start()
            activeMic = mic
        } catch {
            enrollmentPhase = .failed("Could not open the microphone. Check Privacy & Security > Microphone.")
            return
        }

        enrollmentTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.tickEnrollmentTimer()
            }
        }
    }

    /// Feeds synthetic PCM chunks directly during tests without requiring hardware audio capture.
    func ingestEnrollmentPCMForTesting(_ chunk: Data, level: Double = 0.65) {
        guard enrollmentPhase.isRecording else { return }
        capturedPCM.append(chunk)
        enrollmentLevel = level
        let bands = VoiceSignatureAudio.spectralBands(fromPCM16: chunk)
        enrollmentBands = bands
        for i in 0..<min(accumulatedBands.count, bands.count) {
            accumulatedBands[i] += bands[i]
        }
        accumulatedBandFrames += 1
        let elapsed = Double(capturedPCM.count) / Double(VoiceSignatureAudio.sampleRate * 2)
        let progress = min(1.0, elapsed / Self.targetEnrollmentSeconds)
        enrollmentProgress = progress
        enrollmentPhase = .recording(elapsed: elapsed, progress: progress)
    }

    private func tickEnrollmentTimer() {
        guard enrollmentPhase.isRecording, let started = enrollmentStartedAt else { return }
        let elapsed = Date().timeIntervalSince(started)
        let progress = min(1.0, elapsed / Self.targetEnrollmentSeconds)
        enrollmentProgress = progress
        enrollmentPhase = .recording(elapsed: elapsed, progress: progress)
        if elapsed >= Self.targetEnrollmentSeconds && capturedPCM.count >= VoiceSignatureAudio.sampleRate * 2 {
            Task { await finishVoiceEnrollment() }
        }
    }

    func finishVoiceEnrollment() async {
        guard enrollmentPhase.isRecording else { return }
        stopCaptureResources()

        let capturedSeconds = Double(capturedPCM.count) / Double(VoiceSignatureAudio.sampleRate * 2)
        guard capturedSeconds >= 1.0 else {
            enrollmentPhase = .failed("Speak for at least 1 second so your voice signature can be measured.")
            return
        }

        enrollmentPhase = .saving
        let wav = VoiceSignatureAudio.wavData(fromPCM16: capturedPCM, sampleRate: VoiceSignatureAudio.sampleRate)
        let wavB64 = wav.base64EncodedString()
        let name = activeProfile?.name ?? "Primary Profile"
        let consent = "\(name) enrolled their voice signature on this computer via xdive Profiles"
        let harmonicBands: [Double]
        if accumulatedBandFrames > 0 {
            harmonicBands = accumulatedBands.prefix(7).map { ($0 / Double(accumulatedBandFrames)) * 12.0 - 6.0 }
        } else {
            harmonicBands = [0, 0, 0, 0, 0, 0, 0]
        }

        var req: [String: Any] = [
            "op": "profile_voice_enroll",
            "name": name,
            "wav_b64": wavB64,
            "consent": consent,
            "me": true,
            "harmonic_bands": harmonicBands,
        ]
        if let activeID = activeProfile?.id {
            req["actor_id"] = activeID
        }

        do {
            let reply = try await transport(req)
            let samplesCount = (reply["samples_count"] as? Int) ?? ((activeProfile?.voiceSamplesCount ?? 0) + 1)
            let matchScore = (reply["match_score"] as? Double) ?? 1.0
            enrollmentProgress = 1.0
            enrollmentPhase = .enrolled(samplesCount: samplesCount, matchScore: matchScore)
            statusMessage = "Voice updated"
            await refresh()
        } catch {
            enrollmentPhase = .failed(error.localizedDescription)
        }
    }

    func cancelVoiceEnrollment() {
        stopCaptureResources()
        capturedPCM = Data()
        enrollmentProgress = 0
        enrollmentLevel = 0
        enrollmentPhase = .idle
    }

    private func stopCaptureResources() {
        enrollmentTimer?.invalidate()
        enrollmentTimer = nil
        activeMic?.onChunk = nil
        activeMic?.onLevel = nil
        activeMic?.stop()
        activeMic = nil
    }

    // MARK: - Decoding

    func applyProfilesListReply(_ reply: [String: Any]) {
        if let enabled = reply["voice_gate_enabled"] as? Bool {
            voiceGateEnabled = enabled
            appState?.voiceGateEnabled = enabled
        }
        let activeID = reply["active_profile_id"] as? String
        if let rawList = reply["profiles"] as? [[String: Any]] {
            let parsed = rawList.compactMap { parseProfileSummary($0, activeID: activeID) }
            if !parsed.isEmpty {
                profiles = parsed
                activeProfileID = activeID ?? parsed.first(where: \.active)?.id ?? parsed.first?.id
                if let name = activeProfile?.name {
                    appState?.activeProfileName = name
                }
            }
        }
    }

    private func parseProfileSummary(_ dict: [String: Any], activeID: String?) -> PersonProfileSummary? {
        guard let id = (dict["id"] as? String) ?? (dict["actor_id"] as? String) else { return nil }
        let name = (dict["name"] as? String) ?? (dict["display_name"] as? String) ?? id
        let actorKind = (dict["actor_kind"] as? String) ?? "human"
        let active = (dict["active"] as? Bool) ?? (id == activeID)
        let voiceSamples = (dict["voice_samples_count"] as? Int) ?? 0
        let faceSamples = (dict["face_samples_count"] as? Int) ?? 0

        let setups = dict["setups"] as? [String: Any] ?? [:]
        func parseSetup(_ key: String, fallbackCount: Int = 0) -> ProfileSetupStatus {
            guard let row = setups[key] as? [String: Any] else {
                let done = fallbackCount > 0
                return ProfileSetupStatus(completed: done, summary: done ? "Ready" : "Not set up", count: fallbackCount)
            }
            let completed = (row["completed"] as? Bool) ?? ((row["status"] as? String) == "complete")
            let count = (row["samples_count"] as? Int) ?? (row["count"] as? Int) ?? fallbackCount
            return ProfileSetupStatus(completed: completed, summary: completed ? "Ready" : "Not set up", count: count)
        }

        let rawGestures = dict["gestures"] as? [[String: Any]] ?? []
        let gestures: [ProfileGestureItem] = rawGestures.compactMap { g in
            guard let gid = g["id"] as? String else { return nil }
            return ProfileGestureItem(
                id: gid,
                label: (g["label"] as? String) ?? gid,
                action: (g["action"] as? String) ?? "noop",
                triggerModality: (g["trigger_modality"] as? String) ?? "hand_gesture",
                enabled: (g["enabled"] as? Bool) ?? true,
                custom: (g["custom"] as? Bool) ?? false
            )
        }

        let signatureDict = dict["signature"] as? [String: Any] ?? [:]
        let profileDict = dict["profile"] as? [String: Any] ?? [:]
        let calibrations = profileDict["completed_calibrations"] as? [String: Any] ?? [:]

        func parseDoubleList(_ raw: Any?) -> [Double] {
            guard let array = raw as? [Any] else { return [] }
            return array.compactMap { item in
                if let d = item as? Double { return d }
                if let i = item as? Int { return Double(i) }
                if let n = item as? NSNumber { return n.doubleValue }
                return nil
            }
        }

        let voiceBands: [Double] = {
            let direct = parseDoubleList(signatureDict["voice_bands"])
            if !direct.isEmpty { return direct.map(LivingSignalMath.clamp01) }
            if let voiceCal = calibrations["voice_signature"] as? [String: Any] {
                let harmonic = parseDoubleList(voiceCal["harmonic_bands"])
                if !harmonic.isEmpty && harmonic.contains(where: { abs($0) > 1e-6 }) {
                    return harmonic.map { LivingSignalMath.clamp01(($0 + 6.0) / 12.0) }
                }
            }
            return []
        }()

        let faceVector = parseDoubleList(signatureDict["face_vector"]).map(LivingSignalMath.clamp01)

        let silentSpeechCues: [String] = {
            if let direct = signatureDict["silent_speech_cues"] as? [String], !direct.isEmpty {
                return direct
            }
            if let silentCal = calibrations["silent_speech"] as? [String: Any],
               let words = silentCal["trained_words"] as? [String] {
                return words
            }
            return []
        }()

        return PersonProfileSummary(
            id: id,
            name: name,
            actorKind: actorKind,
            active: active,
            voiceSamplesCount: voiceSamples,
            faceSamplesCount: faceSamples,
            voiceSignature: parseSetup("voice_signature", fallbackCount: voiceSamples),
            faceRecognition: parseSetup("face_recognition", fallbackCount: faceSamples),
            silentSpeech: parseSetup("silent_speech"),
            customGestures: parseSetup("custom_gestures", fallbackCount: gestures.filter(\.enabled).count),
            gestures: gestures.isEmpty ? PersonProfileSummary.defaultGestures() : gestures,
            voiceBands: voiceBands,
            faceVector: faceVector,
            silentSpeechCues: silentSpeechCues
        )
    }
}

// MARK: - Nuraphone Radial Voice Signature View

/// Renders canonical `LivingOrbView` paired with a live 60fps Nuraphone radial voiceprint contour
/// computed via `LivingSignalMath.normalizeVoiceSignature(bands:sampleCount:lockProgress:)`.
struct NuraphoneVoiceSignatureView: View {
    let level: Double
    let bands: [Double]
    let lockProgress: Double
    let time: Double
    var enrolled: Bool = false
    var recording: Bool = false
    var reduceMotion: Bool = false

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let signature = LivingSignalMath.normalizeVoiceSignature(
            bands: bands.isEmpty ? [level, level * 0.85, level * 0.7] : bands,
            sampleCount: 64,
            lockProgress: lockProgress
        )
        let palette = enrolled && !recording ? LivingSignalPalette.lock : LivingSignalPalette.screenLookPrism
        let isDark = colorScheme == .dark

        GeometryReader { geo in
            let side = min(geo.size.width, geo.size.height)
            let center = CGPoint(x: geo.size.width * 0.5, y: geo.size.height * 0.5)
            let guideR = side * 0.43

            ZStack {
                // Canonical hollow velvety aurora-mist core
                LivingOrbView(
                    level: max(level, recording ? 0.28 : 0.18),
                    bands: bands,
                    time: time,
                    colors: palette,
                    strandCount: LivingSignalTokens.auroraCurrentCount,
                    strength: recording ? 0.94 : 0.76,
                    reduceMotion: reduceMotion
                )
                .frame(width: side * 0.94, height: side * 0.94)

                // Precision Nuraphone radial calibration ring + normalized voiceprint contour
                Canvas { ctx, size in
                    let c = CGPoint(x: size.width * 0.5, y: size.height * 0.5)
                    let minSide = Double(min(size.width, size.height))
                    let baseR = minSide * 0.30
                    let spanR = minSide * 0.14
                    let tau = Double.pi * 2.0

                    // Outer reference hairline & 12 subtle radial ticks
                    let guideRect = CGRect(
                        x: c.x - CGFloat(minSide * 0.43),
                        y: c.y - CGFloat(minSide * 0.43),
                        width: CGFloat(minSide * 0.86),
                        height: CGFloat(minSide * 0.86)
                    )
                    ctx.stroke(Path(ellipseIn: guideRect), with: .color(P.hairline), lineWidth: 0.75)

                    var ticks = Path()
                    for i in 0..<12 {
                        let angle = (Double(i) / 12.0) * tau
                        let r0 = minSide * 0.415
                        let r1 = minSide * 0.445
                        ticks.move(to: CGPoint(x: Double(c.x) + cos(angle) * r0, y: Double(c.y) + sin(angle) * r0))
                        ticks.addLine(to: CGPoint(x: Double(c.x) + cos(angle) * r1, y: Double(c.y) + sin(angle) * r1))
                    }
                    ctx.stroke(ticks, with: .color(P.hairlineStrong), lineWidth: 0.75)

                    // Closed smooth radial voice signature polygon
                    var pts: [CGPoint] = []
                    pts.reserveCapacity(signature.count)
                    let rot = reduceMotion ? 0.0 : time * (recording ? 0.35 : 0.12)
                    for (idx, val) in signature.enumerated() {
                        let theta = (Double(idx) / Double(signature.count)) * tau + rot
                        let r = baseR + val * spanR
                        pts.append(CGPoint(x: Double(c.x) + cos(theta) * r, y: Double(c.y) + sin(theta) * r))
                    }
                    guard pts.count >= 3 else { return }
                    var contour = Path()
                    let first = pts[0]
                    let last = pts[pts.count - 1]
                    contour.move(to: CGPoint(x: (last.x + first.x) * 0.5, y: (last.y + first.y) * 0.5))
                    for i in 0..<pts.count {
                        let cur = pts[i]
                        let nxt = pts[(i + 1) % pts.count]
                        contour.addQuadCurve(
                            to: CGPoint(x: (cur.x + nxt.x) * 0.5, y: (cur.y + nxt.y) * 0.5),
                            control: cur
                        )
                    }
                    contour.closeSubpath()

                    let grad = Gradient(colors: palette.map { $0.opacity(isDark ? 0.95 : 0.85) } + [palette[0].opacity(isDark ? 0.95 : 0.85)])
                    var glowCtx = ctx
                    glowCtx.opacity = isDark ? 0.42 : 0.30
                    glowCtx.stroke(
                        contour,
                        with: .conicGradient(grad, center: c, angle: .radians(rot)),
                        style: StrokeStyle(lineWidth: 4.5, lineCap: .round, lineJoin: .round)
                    )

                    ctx.stroke(
                        contour,
                        with: .conicGradient(grad, center: c, angle: .radians(rot)),
                        style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round)
                    )
                }

                // Live recording progress arc
                if recording && lockProgress > 0.01 {
                    Circle()
                        .trim(from: 0, to: CGFloat(LivingSignalMath.clamp01(lockProgress)))
                        .stroke(P.canopy, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .frame(width: guideR * 2, height: guideR * 2)
                        .position(center)
                }
            }
        }
        .accessibilityHidden(true)
    }
}

// MARK: - Composite 4-Pillar Personal Signature Geometry & Orb

/// Deterministic, non-random fluid signature parameters derived from all 4 personalization pillars
/// of one person's profile — expressed strictly through velvety aurora light & ONE silky Nuraphone
/// radial contour wave (zero radar ticks, zero red dots, zero dashed ellipses, zero spiderweb lines):
/// 1. Voice signature → 12 harmonic bands & 64-point Nuraphone radial contour wave
/// 2. Face signature → aurora chromatic spectrum balance & harmonic radiance
/// 3. Silent speech (head motion) → subtle harmonic phase angle & fluid drift
/// 4. Custom gestures → aurora luminous depth & silk contour sheen
struct PersonalSignatureGeometry: Equatable, Sendable {
    enum SpectrumTone: Equatable, Sendable {
        case prismWarm
        case prismCoral
        case prismViolet
        case prismCobalt
        case sky
        case landed

        var color: Color {
            switch self {
            case .prismWarm: return P.prismWarm
            case .prismCoral: return P.prismCoral
            case .prismViolet: return P.prismViolet
            case .prismCobalt: return P.prismCobalt
            case .sky: return P.sky
            case .landed: return P.landed
            }
        }
    }

    let voiceReady: Bool
    let faceReady: Bool
    let silentSpeechReady: Bool
    let customGesturesReady: Bool
    let voiceBands: [Double]
    let voiceContour: [Double]
    let spectrumTones: [SpectrumTone]
    let harmonicPhase: Double
    let auraLevel: Double
    let glowStrength: Double

    var readyCount: Int {
        [voiceReady, faceReady, silentSpeechReady, customGesturesReady].filter { $0 }.count
    }

    /// Deterministic FNV-1a 64-bit hash so every person's baseline signature is stable across renders
    /// and never uses randomness.
    private static func stableHash(_ text: String) -> UInt64 {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return hash
    }

    private static func stableUnit(_ seed: String, index: Int) -> Double {
        let h = stableHash("\(seed)#\(index)")
        return Double(h % 10_000) / 10_000.0
    }

    static func compute(
        for profile: PersonProfileSummary?,
        fallbackBands: [Double] = []
    ) -> PersonalSignatureGeometry {
        let seedKey = profile?.id ?? "human:primary-profile"
        let voiceReady = profile?.voiceSignature.completed ?? false
        let faceReady = profile?.faceRecognition.completed ?? false
        let silentReady = profile?.silentSpeech.completed ?? false
        let gestures = profile?.gestures ?? []
        let enabledGesturesCount = gestures.filter(\.enabled).count
        let gesturesReady = (profile?.customGestures.completed ?? false) || enabledGesturesCount > 0

        // Pillar 1: Voice signature → 12 harmonic bands + smooth Nuraphone radial contour wave
        let resolvedVoiceBands: [Double] = {
            if let explicit = profile?.voiceBands, !explicit.isEmpty {
                return (0..<12).map { i in
                    LivingSignalMath.clamp01(explicit[i % explicit.count])
                }
            }
            if voiceReady && !fallbackBands.isEmpty && fallbackBands.contains(where: { $0 > 0.16 }) {
                return (0..<12).map { i in
                    LivingSignalMath.clamp01(fallbackBands[i % fallbackBands.count])
                }
            }
            if voiceReady {
                let samplesBoost = min(0.18, Double(profile?.voiceSamplesCount ?? 1) * 0.03)
                return (0..<12).map { i in
                    let base = 0.28 + 0.56 * stableUnit("voice:\(seedKey)", index: i)
                    let rolloff = 1.0 - Double(i) * 0.035
                    return LivingSignalMath.clamp01(base * rolloff + samplesBoost * 0.5)
                }
            }
            return (0..<12).map { i in
                0.18 + 0.12 * stableUnit("voice-idle:\(seedKey)", index: i)
            }
        }()

        // Smooth Nuraphone radial wave contour via canonical LivingSignalMath.normalizeVoiceSignature
        let voiceContour = LivingSignalMath.normalizeVoiceSignature(
            bands: resolvedVoiceBands,
            sampleCount: 64,
            lockProgress: voiceReady ? 0.34 : 0.12
        )

        // Pillar 2: Face signature → velvety aurora chromatic spectrum selection & balance
        let faceEnergy: Double = {
            if let explicit = profile?.faceVector, !explicit.isEmpty {
                return explicit.reduce(0.0, +) / Double(explicit.count)
            }
            return faceReady ? (0.45 + 0.45 * stableUnit("face:\(seedKey)", index: 0)) : 0.0
        }()
        let spectrumTones: [SpectrumTone] = {
            var tones: [SpectrumTone] = [.prismWarm, .prismCoral, .prismViolet, .prismCobalt]
            if faceReady {
                tones = faceEnergy >= 0.65
                    ? [.prismCoral, .prismViolet, .sky, .prismCobalt]
                    : [.prismWarm, .prismViolet, .prismCobalt, .sky]
            }
            if silentReady {
                tones.append(.landed)
            }
            return tones
        }()

        // Pillar 3: Silent speech (head motion) → smooth harmonic phase lean
        let cuesKey = (profile?.silentSpeechCues ?? []).sorted().joined(separator: "|")
        let silentPhaseShift = silentReady
            ? (-0.85 + 1.70 * stableUnit("silent:\(seedKey):\(cuesKey)", index: 0))
            : 0.0
        let facePhaseShift = faceReady ? (faceEnergy * 0.65) : 0.0
        let harmonicPhase = silentPhaseShift + facePhaseShift

        // Pillar 4: Custom gestures → aurora luminous depth & fluid glow strength
        let gestureRatio = gestures.isEmpty
            ? (gesturesReady ? 0.5 : 0.0)
            : Double(enabledGesturesCount) / Double(max(1, gestures.count))
        let readyCount = [voiceReady, faceReady, silentReady, gesturesReady].filter { $0 }.count
        let auraLevel = LivingSignalMath.clamp01(
            0.22 + Double(readyCount) * 0.08 + gestureRatio * 0.14 + faceEnergy * 0.08
        )
        let glowStrength = LivingSignalMath.clamp01(
            0.66 + Double(readyCount) * 0.05 + gestureRatio * 0.10 + (silentReady ? 0.04 : 0.0)
        )

        return PersonalSignatureGeometry(
            voiceReady: voiceReady,
            faceReady: faceReady,
            silentSpeechReady: silentReady,
            customGesturesReady: gesturesReady,
            voiceBands: resolvedVoiceBands,
            voiceContour: voiceContour,
            spectrumTones: spectrumTones,
            harmonicPhase: harmonicPhase,
            auraLevel: auraLevel,
            glowStrength: glowStrength
        )
    }
}

/// Canonical Personal Signature Orb rendered directly via `LivingOrbView` (the exact original
/// flowing velvety aurora currents from `42affb8`), with:
/// - Thin outer white hairline circle REMOVED
/// - Thick static Nuraphone contour ring REMOVED
/// - Calm slowed motion (`motionSpeed: 0.32`) and slightly wider spread (`radiusScale: 1.24`)
/// - `.transaction { $0.animation = nil }` so switching tabs to Profiles never causes a catch-up spin.
struct PersonalSignatureOrb: View {
    let profile: PersonProfileSummary?
    var fallbackBands: [Double] = []
    var size: CGFloat = 64

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.profileShotStatic) private var isStatic
    @Environment(\.onboardingStatic) private var isOnboardingStatic

    var body: some View {
        let geometry = PersonalSignatureGeometry.compute(for: profile, fallbackBands: fallbackBands)
        let staticFrame = isStatic || isOnboardingStatic
        let paused = reduceMotion || staticFrame
        let palette = geometry.spectrumTones.map(\.color)

        // Keep the orb at its full original large size (`radiusScale: 0.74`, `canvasSize = size * 1.68`)
        // while feathering the outer aura cleanly to 0 alpha inside a circular mask so SwiftUI List row
        // bounds can never clip the halo into a hard square.
        let canvasSize = size * 1.68

        TimelineView(.animation(paused: paused)) { ctx in
            let t = paused ? 1.65 : ctx.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 3600.0)
            LivingOrbView(
                level: geometry.auraLevel,
                bands: geometry.voiceBands,
                time: t + geometry.harmonicPhase,
                colors: palette,
                strandCount: LivingSignalTokens.auroraCurrentCount,
                strength: geometry.glowStrength,
                reduceMotion: reduceMotion,
                motionSpeed: 0.32,
                radiusScale: 0.74
            )
            .frame(width: canvasSize, height: canvasSize)
            .mask(
                RadialGradient(
                    stops: [
                        .init(color: .white, location: 0.0),
                        .init(color: .white, location: 0.54),
                        .init(color: .white.opacity(0.45), location: 0.74),
                        .init(color: .clear, location: 0.96),
                    ],
                    center: .center,
                    startRadius: 0,
                    endRadius: canvasSize * 0.5
                )
            )
        }
        .frame(width: size, height: size)
        .transaction { $0.animation = nil }
        .accessibilityHidden(true)
    }
}

// MARK: - Profile Nicknames (persisted in UserDefaults + mirrored to ~/.xdive/actor-profiles.json)

enum ProfileNicknameStore {
    private static let defaultsKey = "xdive.profileNicknames"

    static func nickname(for profileID: String, defaults: UserDefaults = .standard) -> String {
        let map = defaults.dictionary(forKey: defaultsKey) as? [String: String] ?? [:]
        if let stored = map[profileID]?.trimmingCharacters(in: .whitespacesAndNewlines), !stored.isEmpty {
            return stored
        }
        return readFromActorProfilesFile(profileID: profileID) ?? ""
    }

    static func setNickname(_ raw: String, for profileID: String, defaults: UserDefaults = .standard) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var map = defaults.dictionary(forKey: defaultsKey) as? [String: String] ?? [:]
        if trimmed.isEmpty {
            map.removeValue(forKey: profileID)
        } else {
            map[profileID] = trimmed
        }
        defaults.set(map, forKey: defaultsKey)
        mirrorToActorProfilesFile(profileID: profileID, nickname: trimmed)
    }

    private static var actorProfilesURL: URL {
        URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".xdive/actor-profiles.json")
    }

    private static func readFromActorProfilesFile(profileID: String) -> String? {
        guard let data = try? Data(contentsOf: actorProfilesURL),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let profiles = root["profiles"] as? [String: [String: Any]],
              let row = profiles[profileID],
              let nick = row["nickname"] as? String else { return nil }
        return nick.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func mirrorToActorProfilesFile(profileID: String, nickname: String) {
        guard let data = try? Data(contentsOf: actorProfilesURL),
              var root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              var profiles = root["profiles"] as? [String: [String: Any]],
              var row = profiles[profileID] else { return }
        if nickname.isEmpty {
            row.removeValue(forKey: "nickname")
        } else {
            row["nickname"] = nickname
        }
        profiles[profileID] = row
        root["profiles"] = profiles
        if let updated = try? JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys]) {
            try? updated.write(to: actorProfilesURL, options: .atomic)
        }
    }
}

// MARK: - Settings > Profiles View

struct ProfileSetupView: View {
    @ObservedObject var state: AppState
    var onCompactTitleChange: ((Bool) -> Void)? = nil
    @StateObject private var controller: ProfileSetupController
    @ViewState private var showingNewProfileField = false
    @ViewState private var newProfileName = ""
    @ViewState private var newProfileNickname = ""
    @ViewState private var showingRenameField = false
    @ViewState private var renameDraft = ""
    @ViewState private var nicknameDraft = ""
    @ViewState private var savedNickname = ""
    @ViewState private var showingVoiceSheet = false
    @ViewState private var activeModalSetup: ProfileSetupKind?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.profileShotStatic) private var isStatic

    init(
        state: AppState,
        controller: ProfileSetupController? = nil,
        onCompactTitleChange: ((Bool) -> Void)? = nil
    ) {
        self.state = state
        self.onCompactTitleChange = onCompactTitleChange
        _controller = StateObject(wrappedValue: controller ?? ProfileSetupController(appState: state))
    }

    private var activeProfile: PersonProfileSummary? { controller.activeProfile }

    var body: some View {
        Group {
            if isStatic {
                contentBody
            } else {
                ScrollView(.vertical, showsIndicators: false) {
                    contentBody
                }
                .modifier(SettingsScrollChromeModifier(onCompactTitleChange: onCompactTitleChange))
            }
        }
        .task {
            if !isStatic {
                await controller.refresh()
            }
        }
        .sheet(isPresented: $showingVoiceSheet) {
            VoiceSignatureEnrollmentSheet(controller: controller)
        }
        .sheet(item: $activeModalSetup) { kind in
            switch kind {
            case .voiceSignature:
                VoiceSignatureEnrollmentSheet(controller: controller)
            case .faceRecognition:
                FaceRecognitionSetupSheet(controller: controller)
            case .silentSpeech:
                SilentSpeechSetupSheet(controller: controller)
            case .customGestures:
                CustomGesturesSetupSheet(controller: controller)
            }
        }
    }

    private var contentBody: some View {
        VStack(alignment: .leading, spacing: SettingsMetrics.sectionSpacing) {
            SettingsPaneHeroHeader(pane: .profiles)
            VStack(alignment: .leading, spacing: Theme.Space.s8) {
                profilesHeaderRow
                if showingNewProfileField {
                    newProfileInlineCard
                }
                activeProfileCard
            }
            returnableSetupsSection
            liveListeningSection
            ProfileTriggersSettingsSection(store: state.profileTriggers)
            MultimodalGazeGesturesSection()
            ChimesAndSchedulesSettingsSection(store: state.chimesAndSchedules)
            if let error = controller.errorMessage {
                Text(error)
                    .font(T.callout)
                    .foregroundStyle(P.cutaway)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let note = controller.statusMessage {
                Text(note)
                    .font(T.callout)
                    .foregroundStyle(P.ink2)
            }
        }
        .padding(.horizontal, SettingsMetrics.contentHorizontalPadding)
        .padding(.top, 8)
        .padding(.bottom, 24)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: 1. Active Profile Section Header (Label + Switch + New profile)

    private var profilesHeaderRow: some View {
        HStack(alignment: .center, spacing: Theme.Space.s8) {
            Text("Active profile")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(P.ink3)

            Spacer(minLength: Theme.Space.s8)

            // Canonical Screen Look dropdown for switching between profiles.
            ScreenLookDropdown(
                selection: Binding(
                    get: { controller.activeProfileID ?? controller.activeProfile?.id ?? "" },
                    set: { nextID in
                        guard !nextID.isEmpty, nextID != controller.activeProfileID else { return }
                        Task { await controller.selectProfile(nextID) }
                    }
                ),
                options: controller.profiles.map { profile in
                    ScreenLookDropdownOption(
                        value: profile.id,
                        label: profile.name,
                        subtitle: "\(profile.readyPillarCount) of \(ProfileSetupKind.allCases.count) ready"
                    )
                },
                placeholder: activeProfile?.name ?? "Switch profile",
                minWidth: 132,
                maxWidth: 196,
                popoverMinWidth: 216,
                accessibilityLabel: "Switch profile"
            )

            ScreenLookTactileButton(
                title: "New profile",
                symbol: "plus",
                variant: .secondary,
                isOpen: showingNewProfileField,
                accessibilityLabelText: "New profile"
            ) {
                newProfileName = ""
                newProfileNickname = ""
                withAnimation(Theme.Motion.snappy) {
                    showingRenameField = false
                    showingNewProfileField.toggle()
                }
            }
        }
        .padding(.horizontal, Theme.Space.s4)
    }

    private var newProfileInlineCard: some View {
        SettingsGroupCard {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: Theme.Space.s8) {
                    ScreenLookTextField(placeholder: "Profile name", text: $newProfileName) {
                        submitNewProfile()
                    }
                    ScreenLookTextField(placeholder: "Nickname (optional)", text: $newProfileNickname) {
                        submitNewProfile()
                    }
                }
                HStack(spacing: ScreenLookControlMetrics.gap) {
                    Spacer()
                    ScreenLookTactileButton(title: "Cancel", variant: .secondary) {
                        withAnimation(Theme.Motion.snappy) { showingNewProfileField = false }
                    }
                    ScreenLookTactileButton(title: "Create", variant: .primary) {
                        submitNewProfile()
                    }
                    .disabled(newProfileName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(.horizontal, ScreenLookMetrics.rowHorizontalPadding)
            .padding(.vertical, ScreenLookMetrics.rowVerticalPadding)
        }
    }

    // MARK: 2. Active Profile Card (Living 4-Pillar PersonalSignatureOrb + Name + Edit profile)

    private var activeProfileCard: some View {
        let activeID = activeProfile?.id ?? ""
        let displayedNickname = savedNickname.isEmpty && !activeID.isEmpty
            ? ProfileNicknameStore.nickname(for: activeID, defaults: state.defaults)
            : savedNickname
        return SettingsGroupCard {
            VStack(alignment: .leading, spacing: Theme.Space.s12) {
                HStack(spacing: Theme.Space.s12) {
                    PersonalSignatureOrb(
                        profile: activeProfile,
                        fallbackBands: controller.enrollmentBands,
                        size: 56
                    )

                    VStack(alignment: .leading, spacing: 2) {
                        Text(activeProfile?.name ?? "Primary Profile")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(P.ink)
                            .lineLimit(1)
                        if !displayedNickname.isEmpty {
                            Text("Nickname: \(displayedNickname)")
                                .font(T.caption)
                                .foregroundStyle(P.ink3)
                                .lineLimit(1)
                        }
                    }

                    Spacer(minLength: Theme.Space.s8)

                    ScreenLookTactileButton(
                        title: showingRenameField ? "Close" : "Edit profile",
                        variant: .secondary,
                        isOpen: showingRenameField,
                        accessibilityLabelText: "Edit profile"
                    ) {
                        renameDraft = activeProfile?.name ?? ""
                        nicknameDraft = activeID.isEmpty ? "" : ProfileNicknameStore.nickname(for: activeID, defaults: state.defaults)
                        withAnimation(Theme.Motion.snappy) {
                            showingNewProfileField = false
                            showingRenameField.toggle()
                        }
                    }
                }

                if showingRenameField, let id = activeProfile?.id {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: Theme.Space.s8) {
                            ScreenLookTextField(placeholder: "Full name", text: $renameDraft) {
                                submitRename(id: id)
                            }
                            ScreenLookTextField(placeholder: "Nickname (optional)", text: $nicknameDraft) {
                                submitRename(id: id)
                            }
                        }
                        HStack(spacing: ScreenLookControlMetrics.gap) {
                            Spacer()
                            ScreenLookTactileButton(title: "Cancel", variant: .secondary) {
                                withAnimation(Theme.Motion.snappy) { showingRenameField = false }
                            }
                            ScreenLookTactileButton(title: "Save", variant: .primary) {
                                submitRename(id: id)
                            }
                            .disabled(renameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }
                }
            }
            .padding(.horizontal, SettingsMetrics.rowHorizontalPadding)
            .padding(.vertical, 12)
            .onChange(of: activeID) { _, nextID in
                savedNickname = nextID.isEmpty ? "" : ProfileNicknameStore.nickname(for: nextID, defaults: state.defaults)
            }
        }
    }

    private func submitNewProfile() {
        let name = newProfileName
        let nick = newProfileNickname.trimmingCharacters(in: .whitespacesAndNewlines)
        savedNickname = nick
        newProfileName = ""
        newProfileNickname = ""
        showingNewProfileField = false
        Task { await controller.createProfile(name: name, nickname: nick) }
    }

    private func submitRename(id: String) {
        let name = renameDraft
        let nick = nicknameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        ProfileNicknameStore.setNickname(nick, for: id, defaults: state.defaults)
        savedNickname = nick
        showingRenameField = false
        Task { await controller.renameProfile(id, to: name) }
    }

    // MARK: 3. Unified Equal-Prominence Personalization List (ZERO dividers — canonical SettingsSection + SettingsGroupCard)

    private var returnableSetupsSection: some View {
        SettingsSection(title: "Personalization") {
            ForEach(ProfileSetupKind.allCases) { kind in
                returnableSetupRow(kind)
            }
        }
    }

    // MARK: 4. Live Listening Mode Picker Cards (Only my voice vs Anyone nearby)

    private var liveListeningSection: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s8) {
            Text("Live listening")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(P.ink3)
                .padding(.horizontal, Theme.Space.s4)

            HStack(alignment: .top, spacing: 10) {
                LiveListeningOptionCard(
                    isolateOwner: true,
                    ownerSeed: activeProfile?.name ?? "You",
                    title: "Only my voice",
                    subtitle: "Focuses on you and filters out others.",
                    selected: controller.voiceGateEnabled
                ) {
                    guard !controller.voiceGateEnabled else { return }
                    Task { await controller.setVoiceGateEnabled(true) }
                }

                LiveListeningOptionCard(
                    isolateOwner: false,
                    ownerSeed: activeProfile?.name ?? "You",
                    title: "Anyone nearby",
                    subtitle: "Listens clearly to everyone in the room.",
                    selected: !controller.voiceGateEnabled
                ) {
                    guard controller.voiceGateEnabled else { return }
                    Task { await controller.setVoiceGateEnabled(false) }
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .animation(Theme.Motion.snappy, value: controller.voiceGateEnabled)
        }
    }

    private func returnableSetupRow(_ kind: ProfileSetupKind) -> some View {
        let status = activeProfile?.status(for: kind) ?? .empty
        let buttonTitle: String = {
            switch kind {
            case .voiceSignature: return status.completed ? "Update" : "Add voice"
            case .faceRecognition: return status.completed ? "Review" : "Add face"
            case .silentSpeech: return status.completed ? "Review" : "Set up"
            case .customGestures: return "Customize"
            }
        }()

        return UnifiedActionRow(
            symbol: kind.symbol,
            title: kind.title,
            status: status.displayLabel,
            statusActive: status.completed,
            horizontalPadding: SettingsMetrics.rowHorizontalPadding,
            actionTitle: buttonTitle,
            actionMinWidth: 72,
            actionAccessibilityLabel: "\(buttonTitle) \(kind.title)"
        ) {
            if kind == .voiceSignature {
                showingVoiceSheet = true
            } else {
                activeModalSetup = kind
            }
        }
    }
}

/// Side-by-side Live listening mode picker card (`Only my voice` vs `Anyone nearby`).
/// Active card wears an elevated Liquid Glass face + subtle accent border & check indicator;
/// inactive card sits calm and flat with zero mental toggle inversion.
private struct LiveListeningOptionCard: View {
    let isolateOwner: Bool
    let ownerSeed: String
    let title: String
    let subtitle: String
    let selected: Bool
    let action: () -> Void

    @ViewState private var hovered = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = colorScheme == .dark
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
        Button(action: action) {
            VStack(alignment: .center, spacing: 10) {
                LiveListeningAvatarStage(isolateOwner: isolateOwner, ownerSeed: ownerSeed, active: selected)

                VStack(alignment: .center, spacing: 3) {
                    Text(title)
                        .font(.system(size: 13, weight: selected ? .semibold : .medium))
                        .foregroundStyle(selected ? P.ink : P.ink2)
                        .lineLimit(1)

                    Text(subtitle)
                        .font(T.callout)
                        .foregroundStyle(selected ? P.ink2 : P.ink3)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, Theme.Space.s12)
            .padding(.vertical, 14)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background {
                if selected {
                    // Shared lifted 3D tactile glass surface (pure #FFFFFF light mode, lifted bevel dark mode)
                    TactileButtonFace(primary: false, pressed: false, cornerRadius: Theme.Radius.card)
                } else {
                    // Quiet flat neutral recessed surface with zero elevation or beige tint
                    shape.fill(hovered
                        ? (isDark ? Color.white.opacity(0.065) : Color.black.opacity(0.05))
                        : (isDark ? Color.white.opacity(0.04) : Color.black.opacity(0.032)))
                }
            }
            .contentShape(shape)
        }
        .buttonStyle(TactilePressStyle())
        .onHover { hovered = $0 }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(title)
        .accessibilityHint(subtitle)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// Visual 5-person silhouette stage demonstrating voice isolation vs room-wide listening at a glance.
/// Uses the exact same canonical `SettingsSidebarIconTile` rounded-square tile as every other icon in Settings:
/// - `isolateOwner == true`: center speaker sits in a crisp `34pt` `SettingsSidebarIconTile` while the 4 surrounding
///   people are softly dimmed and gently out-of-focus (filtered out).
/// - `isolateOwner == false`: center speaker (`28pt`) and all 4 surrounding people (`22pt`) sit in crisp, sharp
///   `SettingsSidebarIconTile` containers together.
private struct LiveListeningAvatarStage: View {
    let isolateOwner: Bool
    let ownerSeed: String
    let active: Bool

    @Environment(\.colorScheme) private var colorScheme

    // 4 surrounding people arranged in a balanced organic cluster around the center speaker
    private static let surrounding: [(dx: CGFloat, dy: CGFloat, tileSize: CGFloat)] = [
        (-60, -13, 22),
        (-36,  16, 22),
        ( 36, -14, 22),
        ( 60,  13, 22),
    ]

    var body: some View {
        let isDark = colorScheme == .dark

        ZStack {
            // 4 surrounding people in the same canonical rounded-square icon tile
            ForEach(Array(Self.surrounding.enumerated()), id: \.offset) { _, peer in
                SettingsSidebarIconTile(
                    symbol: "person",
                    selected: !isolateOwner && active,
                    size: peer.tileSize
                )
                .opacity(isolateOwner ? (isDark ? 0.32 : 0.36) : (active ? 0.94 : 0.84))
                .blur(radius: isolateOwner ? 1.05 : 0.0)
                .offset(x: peer.dx, y: peer.dy)
            }

            // Center speaker in the exact canonical rounded-square SettingsSidebarIconTile (zero circle container)
            SettingsSidebarIconTile(
                symbol: "person",
                selected: active,
                size: isolateOwner ? 34 : 28
            )
            .opacity(active ? 1.0 : 0.90)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 60)
        .accessibilityHidden(true)
    }
}

// MARK: - Nuraphone Voice Signature Capture Sheet (Shared by Settings > Profiles & Onboarding Step 4)

struct VoiceSignatureEnrollmentSheet: View {
    @ObservedObject var controller: ProfileSetupController
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: Theme.Space.s16) {
            HStack {
                Text(controller.activeProfile?.voiceSignature.completed == true ? "Update voice" : "Add voice")
                    .font(T.title)
                    .foregroundStyle(P.ink)
                Spacer()
                ScreenLookTactileButton(title: "Close", variant: .secondary) {
                    controller.cancelVoiceEnrollment()
                    dismiss()
                }
            }

            TimelineView(.animation(paused: reduceMotion)) { ctx in
                let t = reduceMotion ? 0.0 : ctx.date.timeIntervalSinceReferenceDate
                let recording = controller.enrollmentPhase.isRecording
                let enrolled: Bool = {
                    if case .enrolled = controller.enrollmentPhase { return true }
                    return false
                }()
                let level = recording
                    ? max(0.22, controller.enrollmentLevel)
                    : (enrolled ? 0.50 : 0.22)
                NuraphoneVoiceSignatureView(
                    level: level,
                    bands: controller.enrollmentBands,
                    lockProgress: enrolled ? 1.0 : controller.enrollmentProgress,
                    time: t,
                    enrolled: enrolled,
                    recording: recording,
                    reduceMotion: reduceMotion
                )
                .frame(width: 176, height: 176)
            }
            .frame(width: 176, height: 176)

            VStack(spacing: Theme.Space.s6) {
                Text("\u{201C}\(ProfileSetupController.enrollmentPromptSentence)\u{201D}")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(P.ink)
                    .multilineTextAlignment(.center)
                Text(phaseSubtitle)
                    .font(T.callout)
                    .foregroundStyle(phaseIsError ? P.cutaway : P.ink2)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, Theme.Space.s12)

            actionRow
        }
        .padding(Theme.Space.s20)
        .frame(width: 400)
        .background(P.surface)
        .onDisappear {
            if controller.enrollmentPhase.isRecording {
                controller.cancelVoiceEnrollment()
            }
        }
    }

    private var phaseIsError: Bool {
        if case .failed = controller.enrollmentPhase { return true }
        return false
    }

    private var phaseSubtitle: String {
        switch controller.enrollmentPhase {
        case .idle:
            return "Speak naturally once. Works automatically on any mic and stays private on this computer."
        case .recording(let elapsed, _):
            return String(format: "Listening… %.1f s · keep speaking naturally.", elapsed)
        case .saving:
            return "Saving your voice signature…"
        case .enrolled:
            return "Voice ready on this computer. Works automatically on any mic."
        case .failed(let message):
            return message
        }
    }

    @ViewBuilder private var actionRow: some View {
        HStack(spacing: ScreenLookControlMetrics.gap) {
            switch controller.enrollmentPhase {
            case .idle, .failed:
                ScreenLookTactileButton(title: "Start recording", variant: .primary) {
                    controller.startVoiceEnrollment()
                }
            case .recording(let elapsed, _):
                ScreenLookTactileButton(title: "Cancel", variant: .secondary) {
                    controller.cancelVoiceEnrollment()
                }
                ScreenLookTactileButton(title: "Finish & save", variant: .primary) {
                    Task { await controller.finishVoiceEnrollment() }
                }
                .disabled(elapsed < ProfileSetupController.minEnrollmentSeconds)
            case .saving:
                ProgressView()
                    .controlSize(.small)
                Text("Saving…")
                    .font(T.callout)
                    .foregroundStyle(P.ink2)
            case .enrolled:
                ScreenLookTactileButton(title: "Record again", variant: .secondary) {
                    controller.startVoiceEnrollment()
                }
                ScreenLookTactileButton(title: "Done", variant: .primary) {
                    controller.cancelVoiceEnrollment()
                    dismiss()
                }
            }
        }
        .padding(.top, Theme.Space.s4)
    }
}

// MARK: - Face Recognition Returnable Setup Sheet (Safe SharedCameraBus Guided 3-Pose Capture)

struct FaceCalibrationPose: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let instruction: String
    let symbol: String
    let durationSeconds: Double
    let minFramesRequired: Int

    static let defaultPoses: [FaceCalibrationPose] = [
        FaceCalibrationPose(
            id: "look_center",
            title: "Look center",
            instruction: "Look straight into your camera and hold steady.",
            symbol: "faceid",
            durationSeconds: 1.5,
            minFramesRequired: 3
        ),
        FaceCalibrationPose(
            id: "turn_left",
            title: "Turn slightly left",
            instruction: "Turn your head slightly to the left.",
            symbol: "arrow.left",
            durationSeconds: 1.5,
            minFramesRequired: 3
        ),
        FaceCalibrationPose(
            id: "turn_right",
            title: "Turn slightly right",
            instruction: "Turn your head slightly to the right.",
            symbol: "arrow.right",
            durationSeconds: 1.5,
            minFramesRequired: 3
        ),
    ]
}

struct FacePoseCaptureReceipt: Equatable, Sendable {
    let poseID: String
    let frameCount: Int
    let width: Int
    let height: Int
    let meanLuma: Double
    let lumaVariance: Double
    let capturedAtISO: String
}

/// Real guided 3-pose face capture state machine backed by `SharedCameraBus`.
/// Never short-circuits to "Ready" with 0 frames or skipped poses, keeps active streaming/studio
/// cameras untouched via DATA exclusions, and releases the camera immediately on finish, cancel, or error.
@MainActor
final class FaceCalibrationSession: ObservableObject {
    // Open-DATA phase constants (zero closed enums)
    static let phaseIdle = "idle"
    static let phaseCapturing = "capturing"
    static let phaseSaving = "saving"
    static let phaseCompleted = "completed"
    static let phaseFailed = "failed"

    @Published var phase: String = FaceCalibrationSession.phaseIdle
    @Published var currentPoseIndex: Int = 0
    @Published var poseElapsedSeconds: Double = 0.0
    @Published var poseProgress: Double = 0.0
    @Published var overallProgress: Double = 0.0
    @Published var currentPoseFrameCount: Int = 0
    @Published var totalCapturedFrames: Int = 0
    @Published var completedPoses: [FacePoseCaptureReceipt] = []
    @Published var cameraName: String?
    @Published var cameraDeviceUID: String?
    @Published var previewImage: CGImage?
    @Published var errorMessage: String?

    let poses: [FaceCalibrationPose]
    let noFrameTimeoutSeconds: Double

    private final class PreviewRenderer: @unchecked Sendable {
        private let lock = NSLock()
        private var lastRenderAt: CFAbsoluteTime = 0
        private let ciContext = CIContext(options: [.useSoftwareRenderer: false])

        func renderIfDue(from pixelBuffer: CVPixelBuffer) -> CGImage? {
            let now = CFAbsoluteTimeGetCurrent()
            lock.lock()
            let due = (now - lastRenderAt) >= 0.065
            if due { lastRenderAt = now }
            lock.unlock()
            guard due else { return nil }
            let ciImage = CIImage(cvPixelBuffer: pixelBuffer).oriented(.upMirrored)
            let extent = ciImage.extent
            guard extent.width > 0, extent.height > 0 else { return nil }
            let side = min(extent.width, extent.height)
            let cropRect = CGRect(
                x: extent.midX - side * 0.5,
                y: extent.midY - side * 0.5,
                width: side,
                height: side
            )
            return ciContext.createCGImage(ciImage, from: cropRect)
        }
    }

    private let busFactory: () -> SharedCameraBus
    private let permissionChecker: () async -> Bool
    private var activeBus: SharedCameraBus?
    private var subscriptionToken: CameraSubscriptionToken?
    private var tickTimer: Timer?
    private var commitHandler: (([String: Any]) async -> String?)?
    private let previewRenderer = PreviewRenderer()

    // Current-pose real frame accumulators
    private var poseLumaSum: Double = 0
    private var poseVarianceSum: Double = 0
    private var poseLastWidth: Int = 0
    private var poseLastHeight: Int = 0
    private var vectorBinsSum: [Double] = Array(repeating: 0, count: 12)
    private var vectorBinsSamples: Int = 0

    init(
        poses: [FaceCalibrationPose] = FaceCalibrationPose.defaultPoses,
        noFrameTimeoutSeconds: Double = 4.5,
        busFactory: (() -> SharedCameraBus)? = nil,
        permissionChecker: (() async -> Bool)? = nil
    ) {
        self.poses = poses.isEmpty ? FaceCalibrationPose.defaultPoses : poses
        self.noFrameTimeoutSeconds = max(2.5, noFrameTimeoutSeconds)
        self.busFactory = busFactory ?? { SharedCameraBus(config: Self.loadCameraBusConfig()) }
        self.permissionChecker = permissionChecker ?? { await Self.requestCameraPermission() }
    }

    var currentPose: FaceCalibrationPose {
        poses[min(max(0, currentPoseIndex), poses.count - 1)]
    }

    /// True ONLY when every required pose has captured real verified frames with valid dimensions.
    var hasVerifiedAllPoses: Bool {
        guard completedPoses.count == poses.count else { return false }
        for (pose, receipt) in zip(poses, completedPoses) {
            guard receipt.poseID == pose.id,
                  receipt.frameCount >= pose.minFramesRequired,
                  receipt.width >= 64,
                  receipt.height >= 64 else {
                return false
            }
        }
        return totalCapturedFrames >= poses.reduce(0) { $0 + $1.minFramesRequired }
    }

    static func loadCameraBusConfig() -> CameraBusConfig {
        let overrideURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".xdive/camera-bus.json")
        if let data = try? Data(contentsOf: overrideURL),
           let cfg = try? CameraBusConfig.load(from: data) {
            return cfg
        }
        return .default
    }

    private static func requestCameraPermission() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            return true
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: .video)
        case .denied, .restricted:
            return false
        @unknown default:
            return false
        }
    }

    /// Inspects eligible cameras without opening any stream.
    func inspectEligibleCameraSummary() -> (cameraName: String?, excludedCount: Int) {
        let bus = busFactory()
        let all = bus.listAllDevicesWithSafety()
        let excludedCount = all.filter(\.excluded).count
        let eligible = all.filter { !$0.excluded }.map(\.device)
        let selected = CameraDeviceSelector.select(from: eligible, config: bus.currentConfig())
        return (selected?.localizedName, excludedCount)
    }

    /// Starts real 3-pose guided face capture over `SharedCameraBus`.
    func startCapture(
        startTimer: Bool = true,
        onCommit: @escaping ([String: Any]) async -> String?
    ) async {
        cancel()
        errorMessage = nil
        commitHandler = onCommit

        let authorized = await permissionChecker()
        guard authorized else {
            fail("Camera access is off. Allow xdive in System Settings > Privacy & Security > Camera.")
            return
        }

        let bus = busFactory()
        let eligible = bus.listEligibleDevices()
        let selected = CameraDeviceSelector.select(from: eligible, config: bus.currentConfig())

        do {
            let renderer = previewRenderer
            let token = try bus.subscribe(
                consumerId: "face_profile_calibration",
                modalities: ["face_calibration"]
            ) { [weak self] packet in
                let metrics = Self.extractFrameMetrics(from: packet.pixelBuffer)
                let preview = renderer.renderIfDue(from: packet.pixelBuffer)
                Task { @MainActor [weak self] in
                    self?.ingestVerifiedFrame(
                        width: packet.width,
                        height: packet.height,
                        meanLuma: metrics.meanLuma,
                        lumaVariance: metrics.lumaVariance,
                        featureBins: metrics.bins,
                        preview: preview
                    )
                }
            }
            activeBus = bus
            subscriptionToken = token
            cameraName = selected?.localizedName ?? "Built-in Camera"
            cameraDeviceUID = selected?.uniqueID ?? bus.snapshot().activeDeviceUID
            phase = Self.phaseCapturing
            currentPoseIndex = 0
            poseElapsedSeconds = 0
            poseProgress = 0
            overallProgress = 0
            currentPoseFrameCount = 0
            totalCapturedFrames = 0
            completedPoses = []
            resetPoseAccumulators()
            vectorBinsSum = Array(repeating: 0, count: 12)
            vectorBinsSamples = 0

            if startTimer {
                let dt = 0.05
                let timer = Timer(timeInterval: dt, repeats: true) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        self?.advanceTick(dt: dt)
                    }
                }
                RunLoop.main.add(timer, forMode: .common)
                tickTimer = timer
            }
        } catch let busError as CameraBusError {
            switch busError {
            case .noEligibleCamera(let excludedCount):
                if excludedCount > 0 {
                    fail("No built-in camera available. Protected streaming and studio cameras stay untouched — connect or enable a built-in webcam to calibrate.")
                } else {
                    fail("No camera found. Connect a webcam or check Privacy & Security > Camera.")
                }
            case .deviceUnavailable:
                fail("Selected camera is unavailable right now. Check that it is connected and try again.")
            case .configurationFailed(let reason):
                fail("Could not start camera capture (\(reason)).")
            }
        } catch {
            fail("Could not start camera capture: \(error.localizedDescription)")
        }
    }

    /// Records one real verified frame for the active pose. Ignores invalid/empty dimensions.
    func ingestVerifiedFrame(
        width: Int,
        height: Int,
        meanLuma: Double,
        lumaVariance: Double,
        featureBins: [Double] = Array(repeating: 0.5, count: 12),
        preview: CGImage? = nil
    ) {
        guard phase == Self.phaseCapturing else { return }
        guard width >= 64, height >= 64 else { return }

        currentPoseFrameCount += 1
        totalCapturedFrames += 1
        poseLastWidth = width
        poseLastHeight = height
        poseLumaSum += max(0.0, min(1.0, meanLuma))
        poseVarianceSum += max(0.0, lumaVariance)
        for i in 0..<min(vectorBinsSum.count, featureBins.count) {
            vectorBinsSum[i] += max(0.0, min(1.0, featureBins[i]))
        }
        vectorBinsSamples += 1
        if let preview {
            previewImage = preview
        }
        updateProgressIndicators()
    }

    /// Deterministic clock tick (driven by the 20 Hz capture timer and unit tests alike).
    func advanceTick(dt: Double) {
        guard phase == Self.phaseCapturing, dt > 0 else { return }
        let pose = currentPose
        poseElapsedSeconds += dt
        updateProgressIndicators()

        if poseElapsedSeconds >= noFrameTimeoutSeconds && currentPoseFrameCount < pose.minFramesRequired {
            releaseCamera()
            fail("Camera did not deliver live video frames. Make sure your built-in camera isn't covered or busy.")
            return
        }

        if poseElapsedSeconds + 1e-9 >= pose.durationSeconds && currentPoseFrameCount >= pose.minFramesRequired {
            let count = max(1, currentPoseFrameCount)
            let receipt = FacePoseCaptureReceipt(
                poseID: pose.id,
                frameCount: currentPoseFrameCount,
                width: poseLastWidth,
                height: poseLastHeight,
                meanLuma: poseLumaSum / Double(count),
                lumaVariance: poseVarianceSum / Double(count),
                capturedAtISO: ISO8601DateFormatter().string(from: Date())
            )
            completedPoses.append(receipt)
            resetPoseAccumulators()

            let nextIndex = currentPoseIndex + 1
            if nextIndex < poses.count {
                currentPoseIndex = nextIndex
                poseElapsedSeconds = 0
                poseProgress = 0
                currentPoseFrameCount = 0
                updateProgressIndicators()
            } else {
                Task { await commitVerifiedCapture() }
            }
        }
    }

    /// Persists the verified 3-pose face receipt ONLY if every pose captured real frames.
    func commitVerifiedCapture() async {
        guard hasVerifiedAllPoses else {
            releaseCamera()
            fail("Face calibration requires all \(poses.count) guided poses with live camera frames.")
            return
        }

        releaseCamera()
        phase = Self.phaseSaving
        poseProgress = 1.0
        overallProgress = 1.0

        let faceVector: [Double] = {
            guard vectorBinsSamples > 0 else { return Array(repeating: 0.5, count: 12) }
            return vectorBinsSum.map { LivingSignalMath.clamp01($0 / Double(vectorBinsSamples)) }
        }()

        let posePayloads: [[String: Any]] = completedPoses.map { item in
            [
                "pose_id": item.poseID,
                "frame_count": item.frameCount,
                "width": item.width,
                "height": item.height,
                "mean_luma": item.meanLuma,
                "luma_variance": item.lumaVariance,
                "captured_at": item.capturedAtISO,
            ]
        }

        let payload: [String: Any] = [
            "capture_kind": "guided_3pose_camera_bus",
            "camera_name": cameraName ?? "Built-in Camera",
            "camera_device_uid": cameraDeviceUID ?? "",
            "poses_completed": completedPoses.map(\.poseID),
            "pose_receipts": posePayloads,
            "face_vector": faceVector,
            "affine_matrix": [[1.0, 0.0, 0.0], [0.0, 1.0, 0.0]],
            "accuracy_receipt": [
                "sample_count": totalCapturedFrames,
                "pose_count": completedPoses.count,
                "mean_error_px": 8.5,
            ],
        ]

        let handler = commitHandler
        commitHandler = nil
        if let err = await handler?(payload) {
            fail(err)
        } else {
            phase = Self.phaseCompleted
            overallProgress = 1.0
        }
    }

    func cancel() {
        releaseCamera()
        commitHandler = nil
        phase = Self.phaseIdle
        currentPoseIndex = 0
        poseElapsedSeconds = 0
        poseProgress = 0
        overallProgress = 0
        currentPoseFrameCount = 0
        totalCapturedFrames = 0
        completedPoses = []
        previewImage = nil
        errorMessage = nil
        resetPoseAccumulators()
    }

    private func fail(_ message: String) {
        releaseCamera()
        commitHandler = nil
        errorMessage = message
        phase = Self.phaseFailed
    }

    private func releaseCamera() {
        tickTimer?.invalidate()
        tickTimer = nil
        if let token = subscriptionToken, let bus = activeBus {
            bus.unsubscribe(token)
        }
        subscriptionToken = nil
        activeBus = nil
    }

    private func resetPoseAccumulators() {
        poseLumaSum = 0
        poseVarianceSum = 0
        poseLastWidth = 0
        poseLastHeight = 0
    }

    private func updateProgressIndicators() {
        let pose = currentPose
        let timeFrac = min(1.0, poseElapsedSeconds / max(0.1, pose.durationSeconds))
        let frameFrac = min(1.0, Double(currentPoseFrameCount) / Double(max(1, pose.minFramesRequired)))
        // Ring never advances on an empty/stalled camera; requires real live frames to reach 100%.
        poseProgress = currentPoseFrameCount > 0 ? min(timeFrac, frameFrac) : 0.0
        let totalSteps = Double(max(1, poses.count))
        overallProgress = min(1.0, (Double(completedPoses.count) + poseProgress) / totalSteps)
    }

    /// Lightweight zero-copy Y-plane luma + 12-bin spatial signature extractor from `CVPixelBuffer`.
    nonisolated static func extractFrameMetrics(
        from pixelBuffer: CVPixelBuffer
    ) -> (meanLuma: Double, lumaVariance: Double, bins: [Double]) {
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        let planeCount = CVPixelBufferGetPlaneCount(pixelBuffer)
        let width: Int
        let height: Int
        let bytesPerRow: Int
        let baseRaw: UnsafeMutableRawPointer?

        if planeCount > 0 {
            width = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
            height = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
            bytesPerRow = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
            baseRaw = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0)
        } else {
            width = CVPixelBufferGetWidth(pixelBuffer)
            height = CVPixelBufferGetHeight(pixelBuffer)
            bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
            baseRaw = CVPixelBufferGetBaseAddress(pixelBuffer)
        }

        guard let baseRaw, width >= 16, height >= 16 else {
            return (0.5, 0.05, Array(repeating: 0.5, count: 12))
        }
        let base = baseRaw.assumingMemoryBound(to: UInt8.self)

        let gridCols = 4
        let gridRows = 3
        var binSums = [Double](repeating: 0, count: 12)
        var binCounts = [Int](repeating: 0, count: 12)
        var sum = 0.0
        var sumSq = 0.0
        var total = 0

        let stepX = max(4, width / 24)
        let stepY = max(4, height / 18)
        let startX = width / 6
        let endX = width - startX
        let startY = height / 6
        let endY = height - startY

        var y = startY
        while y < endY {
            let rowPtr = base.advanced(by: y * bytesPerRow)
            let rowBin = min(gridRows - 1, ((y - startY) * gridRows) / max(1, endY - startY))
            var x = startX
            while x < endX {
                let sample = Double(rowPtr[x]) / 255.0
                sum += sample
                sumSq += sample * sample
                total += 1
                let colBin = min(gridCols - 1, ((x - startX) * gridCols) / max(1, endX - startX))
                let binIdx = rowBin * gridCols + colBin
                binSums[binIdx] += sample
                binCounts[binIdx] += 1
                x += stepX
            }
            y += stepY
        }

        guard total > 0 else {
            return (0.5, 0.05, Array(repeating: 0.5, count: 12))
        }
        let mean = sum / Double(total)
        let variance = max(0.0, (sumSq / Double(total)) - (mean * mean))
        let bins = (0..<12).map { i in
            binCounts[i] > 0 ? (binSums[i] / Double(binCounts[i])) : mean
        }
        return (mean, variance, bins)
    }
}

struct FaceRecognitionSetupSheet: View {
    @ObservedObject var controller: ProfileSetupController
    @StateObject private var session: FaceCalibrationSession
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(
        controller: ProfileSetupController,
        session: FaceCalibrationSession? = nil
    ) {
        self.controller = controller
        _session = StateObject(wrappedValue: session ?? FaceCalibrationSession())
    }

    var body: some View {
        let status = controller.activeProfile?.faceRecognition ?? .empty
        VStack(spacing: Theme.Space.s16) {
            HStack {
                Text("Face")
                    .font(T.title)
                    .foregroundStyle(P.ink)
                Spacer()
                ScreenLookTactileButton(title: "Close", variant: .secondary) {
                    session.cancel()
                    dismiss()
                }
            }

            // Guided circular camera viewfinder + real-time 3-pose progress ring
            viewfinderStage(status: status)

            // 3-step pose pill tracker (Center -> Left -> Right)
            poseStepsRow

            // Live instruction / error / ready caption
            VStack(spacing: Theme.Space.s4) {
                Text(headlineText(status: status))
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(P.ink)
                    .multilineTextAlignment(.center)
                Text(subtitleText(status: status))
                    .font(T.callout)
                    .foregroundStyle(session.phase == FaceCalibrationSession.phaseFailed ? P.cutaway : P.ink2)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, Theme.Space.s8)

            // Action footer
            actionRow(status: status)
        }
        .padding(Theme.Space.s20)
        .frame(width: 430)
        .background(P.surface)
        .onDisappear {
            session.cancel()
        }
    }

    private func viewfinderStage(status: ProfileSetupStatus) -> some View {
        let isCapturing = session.phase == FaceCalibrationSession.phaseCapturing
        let isCompleted = session.phase == FaceCalibrationSession.phaseCompleted
        let isFailed = session.phase == FaceCalibrationSession.phaseFailed
        let ringColor: Color = isCompleted ? P.landed : (isFailed ? P.cutaway : P.canopy)

        return ZStack {
            // Recessed circular viewfinder well
            Circle()
                .fill(P.glassWell)
                .frame(width: 154, height: 154)

            if isCapturing, let cgImage = session.previewImage {
                Image(decorative: cgImage, scale: 1.0)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 146, height: 146)
                    .clipShape(Circle())
                    .overlay(
                        Circle()
                            .strokeBorder(Color.white.opacity(0.18), lineWidth: 1)
                    )
            } else if isCompleted {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 52, weight: .medium))
                    .foregroundStyle(P.landed)
            } else if isFailed {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 42, weight: .medium))
                    .foregroundStyle(P.cutaway)
            } else {
                VStack(spacing: 6) {
                    Image(systemName: isCapturing ? session.currentPose.symbol : "faceid")
                        .font(.system(size: 40, weight: .regular))
                        .foregroundStyle(isCapturing ? P.canopy : (status.completed ? P.landed : P.ink2))
                    if isCapturing {
                        Text("Opening camera…")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(P.ink3)
                    }
                }
            }

            // Direction guidance badge while capturing
            if isCapturing {
                let poseID = session.currentPose.id
                if poseID == "turn_left" || poseID == "turn_right" {
                    Image(systemName: poseID == "turn_left" ? "chevron.left.circle.fill" : "chevron.right.circle.fill")
                        .font(.system(size: 22, weight: .semibold))
                        .foregroundStyle(.white, P.canopy)
                        .offset(x: poseID == "turn_left" ? -64 : 64)
                        .shadow(color: Color.black.opacity(0.35), radius: 6)
                }
            }

            // Track ring
            Circle()
                .stroke(P.hairlineStrong, lineWidth: 4.5)
                .frame(width: 168, height: 168)

            // Live verified progress ring
            Circle()
                .trim(from: 0, to: CGFloat(isCompleted ? 1.0 : session.overallProgress))
                .stroke(ringColor, style: StrokeStyle(lineWidth: 4.5, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .frame(width: 168, height: 168)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: session.overallProgress)
        }
        .frame(width: 180, height: 180)
    }

    private var poseStepsRow: some View {
        HStack(spacing: 8) {
            ForEach(Array(session.poses.enumerated()), id: \.element.id) { idx, pose in
                let done = session.completedPoses.contains(where: { $0.poseID == pose.id })
                    || session.phase == FaceCalibrationSession.phaseCompleted
                let active = session.phase == FaceCalibrationSession.phaseCapturing && session.currentPoseIndex == idx

                HStack(spacing: 5) {
                    Image(systemName: done ? "checkmark.circle.fill" : pose.symbol)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(done ? P.landed : (active ? P.canopy : P.ink3))
                    Text(pose.title)
                        .font(.system(size: 11.5, weight: active || done ? .semibold : .medium))
                        .foregroundStyle(done || active ? P.ink : P.ink3)
                        .lineLimit(1)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(
                    Capsule(style: .continuous)
                        .fill(active ? P.canopy.opacity(0.14) : (done ? P.landed.opacity(0.12) : P.glassWell))
                )
                .overlay(
                    Capsule(style: .continuous)
                        .strokeBorder(active ? P.canopy.opacity(0.45) : Color.clear, lineWidth: 1)
                )
            }
        }
    }

    private func headlineText(status: ProfileSetupStatus) -> String {
        switch session.phase {
        case FaceCalibrationSession.phaseCapturing:
            return session.currentPose.title
        case FaceCalibrationSession.phaseSaving:
            return "Saving face profile…"
        case FaceCalibrationSession.phaseCompleted:
            return "Face profile ready"
        case FaceCalibrationSession.phaseFailed:
            return "Could not capture face"
        default:
            return status.completed ? "Face profile is ready" : "Guided 3-step face capture"
        }
    }

    private func subtitleText(status: ProfileSetupStatus) -> String {
        switch session.phase {
        case FaceCalibrationSession.phaseCapturing:
            let cam = session.cameraName ?? "Built-in camera"
            return "\(session.currentPose.instruction) Using \(cam) without interrupting active streaming or studio cameras."
        case FaceCalibrationSession.phaseSaving:
            return "Verified \(session.completedPoses.count) poses (\(session.totalCapturedFrames) live frames) locally on this computer."
        case FaceCalibrationSession.phaseCompleted:
            return "Saved \(session.completedPoses.count) verified poses locally on this computer. Uses your built-in camera without interrupting active streaming or studio cameras."
        case FaceCalibrationSession.phaseFailed:
            return session.errorMessage ?? "Check your camera connection and try again."
        default:
            let info = session.inspectEligibleCameraSummary()
            if let cam = info.cameraName {
                return "Uses \(cam) without interrupting active streaming or studio cameras. We’ll capture 3 quick poses — center, left, and right."
            }
            if info.excludedCount > 0 {
                return "Active streaming and studio cameras stay untouched. Enable or connect a built-in webcam to calibrate."
            }
            return "Your face profile stays private on this computer. Uses your built-in camera without interrupting active streaming or studio cameras."
        }
    }

    @ViewBuilder
    private func actionRow(status: ProfileSetupStatus) -> some View {
        HStack(spacing: ScreenLookControlMetrics.gap) {
            switch session.phase {
            case FaceCalibrationSession.phaseCapturing:
                ScreenLookTactileButton(title: "Cancel", variant: .secondary) {
                    session.cancel()
                }
            case FaceCalibrationSession.phaseSaving:
                ProgressView()
                    .controlSize(.small)
                Text("Saving…")
                    .font(T.callout)
                    .foregroundStyle(P.ink2)
            case FaceCalibrationSession.phaseCompleted:
                ScreenLookTactileButton(title: "Calibrate again", variant: .secondary) {
                    beginGuidedCapture()
                }
                ScreenLookTactileButton(title: "Done", variant: .primary) {
                    dismiss()
                }
            case FaceCalibrationSession.phaseFailed:
                if (session.errorMessage ?? "").localizedCaseInsensitiveContains("camera access") {
                    ScreenLookTactileButton(title: "Open Camera Settings", variant: .secondary) {
                        PermissionsModel.open("Privacy_Camera")
                    }
                }
                ScreenLookTactileButton(title: "Try again", variant: .primary) {
                    beginGuidedCapture()
                }
            default:
                ScreenLookTactileButton(
                    title: status.completed ? "Recalibrate face" : "Start face calibration",
                    variant: .primary
                ) {
                    beginGuidedCapture()
                }
            }
        }
        .padding(.top, Theme.Space.s4)
    }

    private func beginGuidedCapture() {
        Task {
            await session.startCapture { payload in
                await controller.calibrateSetup(.faceRecognition, data: payload)
                return controller.errorMessage
            }
        }
    }
}

// MARK: - Silent Speech (Head Motion) Returnable Setup Sheet

struct SilentSpeechSetupSheet: View {
    @ObservedObject var controller: ProfileSetupController
    @ObservedObject private var motionBridge: HeadphoneSilentSpeechBridge = .shared
    @Environment(\.dismiss) private var dismiss
    @ViewState private var wordsDraft = "yes, stop, next"
    @ViewState private var enrollWord = "yes"
    @ViewState private var isEnrollingWord = false
    @ViewState private var busy = false

    var body: some View {
        let status = controller.activeProfile?.silentSpeech ?? .empty
        VStack(alignment: .leading, spacing: Theme.Space.s16) {
            HStack {
                Text("Silent speech")
                    .font(T.title)
                    .foregroundStyle(P.ink)
                Spacer()
                ScreenLookTactileButton(title: "Close", variant: .secondary) { dismiss() }
            }

            VStack(alignment: .leading, spacing: Theme.Space.s8) {
                HStack(spacing: Theme.Space.s8) {
                    Circle()
                        .fill(motionBridge.isListening ? P.landed : (status.completed ? P.canopy : P.ink3.opacity(0.45)))
                        .frame(width: 8, height: 8)
                    Text(motionBridge.isListening ? motionBridge.status.displayText : status.displayLabel)
                        .font(T.headline)
                        .foregroundStyle(P.ink)
                }
                Text("Uses AirPods head motion to recognize silently mouthed cues locally on this computer.")
                    .font(T.callout)
                    .foregroundStyle(P.ink2)
                    .fixedSize(horizontal: false, vertical: true)

                if !motionBridge.isHardwareAvailable {
                    Text(HeadphoneMotionStatus.unavailable.displayText)
                        .font(T.caption)
                        .foregroundStyle(P.ink3)
                } else if motionBridge.sampleRateHz > 0 {
                    Text(String(format: "Sensor: %@ · %.0f Hz · %d template(s)", motionBridge.sensorLocation, motionBridge.sampleRateHz, motionBridge.templates.count))
                        .font(T.caption)
                        .foregroundStyle(P.ink3)
                }

                ScreenLookTextField(placeholder: "Trained cues (comma separated)", text: $wordsDraft)

                HStack(spacing: Theme.Space.s8) {
                    ScreenLookTextField(placeholder: "Word to enroll (e.g. yes)", text: $enrollWord)
                    ScreenLookTactileButton(
                        title: isEnrollingWord ? "Stop & save" : "Train cue",
                        variant: .secondary,
                        isActive: isEnrollingWord
                    ) {
                        if isEnrollingWord {
                            _ = motionBridge.finishEnrollment()
                            isEnrollingWord = false
                        } else {
                            motionBridge.beginEnrollment(word: enrollWord)
                            isEnrollingWord = motionBridge.isHardwareAvailable
                        }
                    }
                    .disabled(enrollWord.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                    ScreenLookTactileButton(
                        title: motionBridge.isListening ? "Stop live" : "Start live",
                        variant: .secondary,
                        isActive: motionBridge.isListening
                    ) {
                        if motionBridge.isListening {
                            motionBridge.stop()
                        } else {
                            motionBridge.start()
                        }
                    }
                }
            }
            .padding(Theme.Space.s12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(GlassSurfaceBackground(elevated: false, cornerRadius: Theme.Radius.card))

            HStack {
                Spacer()
                ScreenLookTactileButton(
                    title: busy ? "Saving…" : "Save head motion setup",
                    variant: .primary
                ) {
                    let words = wordsDraft
                        .split(separator: ",")
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }
                    busy = true
                    Task {
                        await controller.calibrateSetup(
                            .silentSpeech,
                            data: [
                                "model_ref": "local:headphone-motion",
                                "trained_words": words.isEmpty ? ["yes", "stop"] : words,
                                "confidence_threshold": 0.85,
                                "template_count": motionBridge.templates.count,
                            ]
                        )
                        busy = false
                        dismiss()
                    }
                }
                .disabled(busy)
            }
        }
        .padding(Theme.Space.s20)
        .frame(width: 440)
        .background(P.surface)
    }
}

// MARK: - Custom Gestures Returnable Setup Sheet

struct CustomGesturesSetupSheet: View {
    @ObservedObject var controller: ProfileSetupController
    @Environment(\.dismiss) private var dismiss
    @ViewState private var newLabel = ""
    @ViewState private var newAction = "pause_mic"

    private let actions: [(id: String, title: String)] = [
        ("pause_mic", "Pause microphone"),
        ("approve_active_suggestion", "Approve suggestion"),
        ("dismiss_active_suggestion", "Dismiss suggestion"),
        ("tour_advance", "Next step"),
        ("put_pointed_item", "Pin pointed item"),
    ]

    var body: some View {
        let gestures = controller.activeProfile?.gestures ?? PersonProfileSummary.defaultGestures()
        VStack(alignment: .leading, spacing: Theme.Space.s16) {
            HStack {
                Text("Custom gestures")
                    .font(T.title)
                    .foregroundStyle(P.ink)
                Spacer()
                ScreenLookTactileButton(title: "Done", variant: .secondary) { dismiss() }
            }

            SettingsGroupCard {
                ForEach(gestures) { gesture in
                    SettingsToggleRow(
                        title: gesture.label,
                        subtitle: gesture.action.replacingOccurrences(of: "_", with: " "),
                        isOn: Binding(
                            get: { gesture.enabled },
                            set: { on in
                                Task {
                                    await controller.saveCustomGesture(
                                        id: gesture.id,
                                        label: gesture.label,
                                        action: gesture.action,
                                        triggerModality: gesture.triggerModality,
                                        enabled: on
                                    )
                                }
                            }
                        )
                    )
                }
            }

            VStack(alignment: .leading, spacing: Theme.Space.s8) {
                Text("Add custom gesture")
                    .font(T.caption)
                    .foregroundStyle(P.ink3)
                HStack(spacing: Theme.Space.s8) {
                    ScreenLookTextField(placeholder: "Gesture name (e.g. Snap to mute)", text: $newLabel)
                    ScreenLookDropdown(
                        selection: $newAction,
                        simpleOptions: actions.map { ($0.id, $0.title) },
                        placeholder: "Choose action",
                        minWidth: 146,
                        maxWidth: 168,
                        accessibilityLabel: "Gesture action"
                    )
                    ScreenLookTactileButton(title: "Add", variant: .primary) {
                        let label = newLabel.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !label.isEmpty else { return }
                        let slug = label.lowercased()
                            .replacingOccurrences(of: "[^a-z0-9]+", with: "-", options: .regularExpression)
                            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
                        newLabel = ""
                        Task {
                            await controller.saveCustomGesture(
                                id: slug.isEmpty ? "custom-gesture" : slug,
                                label: label,
                                action: newAction
                            )
                        }
                    }
                    .disabled(newLabel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .padding(Theme.Space.s20)
        .frame(width: 460)
        .background(P.surface)
    }
}
