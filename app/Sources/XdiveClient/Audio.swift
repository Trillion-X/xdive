import AudioToolbox
import AVFoundation
import Combine
import CoreAudio
import Foundation
import ScreenLookMacChrome

/// Converts any PCM buffer to 24 kHz mono 16-bit little-endian samples.
public final class PCMConverter {
    public static let outputFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 24_000, channels: 1, interleaved: true)!
    public let inputFormat: AVAudioFormat
    let converter: AVAudioConverter

    public init?(from input: AVAudioFormat) {
        guard let c = AVAudioConverter(from: input, to: Self.outputFormat) else { return nil }
        // A discrete microphone layout has no speaker positions for a mono
        // downmix. Core Audio may return full buffers of zeros in that case.
        // Take the first input channel, leaving standard layouts unchanged.
        if input.channelCount > 1,
           input.channelLayout?.layoutTag == (kAudioChannelLayoutTag_DiscreteInOrder | input.channelCount) {
            c.channelMap = [0]
        }
        inputFormat = input
        converter = c
    }

    /// Converted samples as a buffer speech recognition and level meters take.
    static func floatBuffer(_ samples: [Int16]) -> AVAudioPCMBuffer? {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: outputFormat.sampleRate, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
              let out = buffer.floatChannelData?[0] else { return nil }
        for (i, sample) in samples.enumerated() { out[i] = Float(sample) / 32_768 }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        return buffer
    }

    public func convert(_ buffer: AVAudioPCMBuffer) -> [Int16] {
        let ratio = Self.outputFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio + 32)
        guard let out = AVAudioPCMBuffer(pcmFormat: Self.outputFormat, frameCapacity: capacity) else { return [] }
        var fed = false
        var err: NSError?
        converter.convert(to: out, error: &err) { _, status in
            if fed {
                status.pointee = .noDataNow
                return nil
            }
            fed = true
            status.pointee = .haveData
            return buffer
        }
        guard err == nil, let p = out.int16ChannelData else { return [] }
        return Array(UnsafeBufferPointer(start: p[0], count: Int(out.frameLength)))
    }
}

/// Collects samples and emits fixed-size chunks (default 40 ms at 24 kHz).
public struct PCMChunker {
    public let samplesPerChunk: Int
    var pending: [Int16] = []

    public init(chunkMs: Int = 40, sampleRate: Int = 24_000) {
        precondition((20...40).contains(chunkMs), "chunks are 20-40 ms")
        samplesPerChunk = sampleRate * chunkMs / 1000
    }

    /// Little-endian PCM16 chunks ready to send.
    public mutating func push(_ samples: [Int16]) -> [Data] {
        pending += samples
        var out: [Data] = []
        while pending.count >= samplesPerChunk {
            let chunk = pending.prefix(samplesPerChunk)
            pending.removeFirst(samplesPerChunk)
            out.append(Self.littleEndian(Array(chunk)))
        }
        return out
    }

    public mutating func flush() -> Data? {
        guard !pending.isEmpty else { return nil }
        defer { pending.removeAll() }
        return Self.littleEndian(pending)
    }

    public static func littleEndian(_ s: [Int16]) -> Data {
        var d = Data(capacity: s.count * 2)
        for v in s {
            let u = UInt16(bitPattern: v)
            d.append(UInt8(u & 0xFF))
            d.append(UInt8(u >> 8))
        }
        return d
    }
}

/// Perceptual RMS level & real-time 12-band vocal spectrum in 0...1 driving the living silk waves.
/// Noise floor at -58 dBFS stays strictly 0.0 (calm resting filament in room silence),
/// while typical conversational MacBook Pro / AirPods speech (-46 to -20 dBFS)
/// lifts immediately into 0.35–0.90 for instant zero-latency reactivity without clipping.
public enum AudioLevel {
    /// Noise-floor gate in dBFS (~0.00126 RMS). Audio at or below this floor returns 0.0.
    public static let noiseFloorDB: Double = -58.0
    /// Speech ceiling in dBFS (~0.1585 RMS) mapped to 1.0.
    public static let speechCeilingDB: Double = -16.0
    /// Perceptual power curve exponent lifting conversational speech smoothly above the floor.
    public static let perceptualExponent: Double = 0.72
    /// 12 logarithmically spaced vocal-range resonator centers (Hz) spanning fundamental to sibilance.
    public static let spectralBandCentersHz: [Double] = [
        110, 165, 240, 340, 480, 680, 950, 1320, 1850, 2550, 3500, 4800,
    ]

    public static func rms(_ s: [Int16]) -> Double {
        guard !s.isEmpty else { return 0 }
        var sum = 0.0
        for v in s { let f = Double(v) / 32768; sum += f * f }
        return (sum / Double(s.count)).squareRoot()
    }

    public static func rms(_ s: ArraySlice<Int16>) -> Double {
        guard !s.isEmpty else { return 0 }
        var sum = 0.0
        for v in s { let f = Double(v) / 32768; sum += f * f }
        return (sum / Double(s.count)).squareRoot()
    }

    public static func perceptualLevel(rms r: Double) -> Double {
        guard r.isFinite, r > 0 else { return 0 }
        let db = 20 * log10(r)
        guard db > noiseFloorDB else { return 0 }
        let span = max(1.0, speechCeilingDB - noiseFloorDB)
        let norm = min(1.0, max(0.0, (db - noiseFloorDB) / span))
        return min(1.0, max(0.0, pow(norm, perceptualExponent)))
    }

    public static func level(_ s: [Int16]) -> Double {
        perceptualLevel(rms: rms(s))
    }

    /// Low-latency perceptual level across 20 ms sub-windows so large Core Audio tap buffers
    /// never smear sharp spoken syllable transients while silence remains strictly 0.0.
    public static func instantLevel(_ s: [Int16], windowSamples: Int = 480) -> Double {
        guard !s.isEmpty else { return 0 }
        let step = max(64, windowSamples)
        if s.count <= step {
            return level(s)
        }
        let tailStart = max(0, s.count - step)
        let tailLevel = perceptualLevel(rms: rms(s[tailStart..<s.count]))
        var peakLevel = tailLevel
        var offset = 0
        while offset < tailStart {
            let end = min(s.count, offset + step)
            let lv = perceptualLevel(rms: rms(s[offset..<end]))
            if lv > peakLevel { peakLevel = lv }
            offset += step
        }
        return max(tailLevel, peakLevel * 0.85)
    }

    /// Computes 12 real perceptual frequency-band energies in `[0, 1]` from PCM16 samples via
    /// Hann-windowed Goertzel resonators. Returns all zeros when the window sits below the noise floor.
    public static func spectralBands(_ s: [Int16], sampleRate: Double = 24_000) -> [Double] {
        let bandCount = spectralBandCentersHz.count
        guard s.count >= 32, sampleRate > 0 else { return Array(repeating: 0.0, count: bandCount) }

        // Analyze the newest 20 ms (480 samples @ 24 kHz) — or the loudest 480-sample sub-window
        // if a transient occurred slightly earlier in a large Core Audio buffer.
        let windowLen = min(480, s.count)
        let slice: ArraySlice<Int16>
        if s.count <= windowLen {
            slice = s[...]
        } else {
            let tailStart = s.count - windowLen
            var bestStart = tailStart
            var bestRMS = rms(s[tailStart..<s.count])
            if bestRMS == 0 {
                var offset = 0
                while offset + windowLen <= tailStart {
                    let candidate = rms(s[offset..<(offset + windowLen)])
                    if candidate > bestRMS {
                        bestRMS = candidate
                        bestStart = offset
                    }
                    offset += windowLen
                }
            }
            slice = s[bestStart..<(bestStart + windowLen)]
        }

        guard perceptualLevel(rms: rms(slice)) > 0 else {
            return Array(repeating: 0.0, count: bandCount)
        }

        let n = slice.count
        let nDouble = Double(n)
        let denom = Double(max(1, n - 1))
        var windowed = [Double](repeating: 0, count: n)
        var idx = 0
        for sample in slice {
            let hann = 0.5 * (1.0 - cos(2.0 * Double.pi * Double(idx) / denom))
            windowed[idx] = (Double(sample) / 32768.0) * hann
            idx += 1
        }

        let scaleToRMS = (2.0 * 2.0.squareRoot()) / nDouble
        var out = [Double](repeating: 0, count: bandCount)
        for (b, freq) in spectralBandCentersHz.enumerated() {
            guard freq < sampleRate * 0.49 else { continue }
            let omega = 2.0 * Double.pi * freq / sampleRate
            let coeff = 2.0 * cos(omega)
            var s1 = 0.0
            var s2 = 0.0
            for x in windowed {
                let s0 = x + coeff * s1 - s2
                s2 = s1
                s1 = s0
            }
            let power = max(0.0, s1 * s1 + s2 * s2 - coeff * s1 * s2)
            let bandRMS = power.squareRoot() * scaleToRMS
            out[b] = perceptualLevel(rms: bandRMS)
        }
        return out
    }
}

/// Request access without opening an audio stream.
@MainActor
public final class MicrophonePermission: ObservableObject {
    @Published public private(set) var status: AVAuthorizationStatus
    @Published public private(set) var requesting = false
    private let readStatus: () -> AVAuthorizationStatus
    private let request: () async -> Bool

    public convenience init() {
        self.init(readStatus: { MicStreamer.permission },
                  request: { await AVCaptureDevice.requestAccess(for: .audio) })
    }

    init(readStatus: @escaping () -> AVAuthorizationStatus, request: @escaping () async -> Bool) {
        self.readStatus = readStatus
        self.request = request
        status = readStatus()
    }

    public func refresh() {
        let current = readStatus()
        if current != status { status = current }
    }

    public func resolve(openSettings: () -> Void) async {
        guard !requesting else { return }
        refresh()
        guard status == .notDetermined else {
            openSettings()
            return
        }
        requesting = true
        defer { requesting = false }
        _ = await request()
        refresh()
    }
}

/// Studio-grade 55 ms cubic-Bezier gain fade-out envelope so barge-in interrupts and
/// stopping never hard-cut audio with an audible pop or click.
///
/// Uses the `easeOutCubic` cubic-Bezier gain curve `g(t) = (1 - t)^3` (`t ∈ [0, 1]`),
/// which starts at `1.0`, decreases strictly monotonically to `0.0`, and reaches zero slope
/// (`g'(1) = 0`) at buffer end with `< 0.003` sample-to-sample step at 24 kHz.
public struct AudioFadeEnvelope: Equatable, Sendable {
    public static let defaultDurationMs: Double = 55.0
    public static let defaultInterrupt = AudioFadeEnvelope(durationMs: defaultDurationMs)

    /// Dedicated high-priority serial render queue for non-blocking mixer gain ramps.
    public static let renderQueue = DispatchQueue(label: "ai.xdive.audio.fade-render", qos: .userInteractive)

    public let durationMs: Double

    public init(durationMs: Double = Self.defaultDurationMs) {
        self.durationMs = max(5.0, durationMs)
    }

    /// Number of audio frames covered by this fade envelope at `sampleRate`.
    public func sampleCount(at sampleRate: Double) -> Int {
        guard sampleRate > 0 else { return 0 }
        return max(1, Int((sampleRate * durationMs / 1000.0).rounded()))
    }

    /// Evaluates the cubic-Bezier fade-out gain in `[0.0, 1.0]` for normalized time `t ∈ [0, 1]`.
    /// `easeOutCubic(t) = 1 - (1 - t)^3`, so fade-out gain is `1 - easeOutCubic(t) = (1 - t)^3`.
    public func gain(atNormalizedTime t: Double) -> Double {
        let clamped = min(1.0, max(0.0, t))
        let inv = 1.0 - clamped
        return inv * inv * inv
    }

    /// Precomputes `count` monotonic cubic-Bezier fade-out gain multipliers from `1.0` to `0.0`.
    public func gainCurve(sampleCount count: Int) -> [Float] {
        guard count > 0 else { return [] }
        if count == 1 { return [0.0] }
        let denom = Double(count - 1)
        return (0..<count).map { idx in
            Float(gain(atNormalizedTime: Double(idx) / denom))
        }
    }

    /// Applies the cubic-Bezier fade-out envelope to the tail of a Float32 PCM buffer in place.
    public func applyFadeOut(to samples: inout [Float], sampleRate: Double = 24_000) {
        guard !samples.isEmpty else { return }
        let fadeLen = min(samples.count, sampleCount(at: sampleRate))
        guard fadeLen > 0 else { return }
        let start = samples.count - fadeLen
        let curve = gainCurve(sampleCount: fadeLen)
        for i in 0..<fadeLen {
            samples[start + i] *= curve[i]
        }
    }

    /// Applies the cubic-Bezier fade-out envelope to the tail of an Int16 PCM buffer in place.
    public func applyFadeOut(to samples: inout [Int16], sampleRate: Double = 24_000) {
        guard !samples.isEmpty else { return }
        let fadeLen = min(samples.count, sampleCount(at: sampleRate))
        guard fadeLen > 0 else { return }
        let start = samples.count - fadeLen
        let curve = gainCurve(sampleCount: fadeLen)
        for i in 0..<fadeLen {
            let scaled = Double(samples[start + i]) * Double(curve[i])
            samples[start + i] = Int16(max(-32768.0, min(32767.0, scaled.rounded())))
        }
    }

    /// Applies the cubic-Bezier fade-out envelope across all channels of an `AVAudioPCMBuffer`.
    public func applyFadeOut(to buffer: AVAudioPCMBuffer) {
        let frameCount = Int(buffer.frameLength)
        guard frameCount > 0 else { return }
        let fadeLen = min(frameCount, sampleCount(at: buffer.format.sampleRate))
        guard fadeLen > 0 else { return }
        let start = frameCount - fadeLen
        let curve = gainCurve(sampleCount: fadeLen)
        let channels = Int(buffer.format.channelCount)
        if let floatData = buffer.floatChannelData {
            for ch in 0..<channels {
                let ptr = floatData[ch]
                for i in 0..<fadeLen {
                    ptr[start + i] *= curve[i]
                }
            }
        } else if let int16Data = buffer.int16ChannelData {
            for ch in 0..<channels {
                let ptr = int16Data[ch]
                for i in 0..<fadeLen {
                    let scaled = Double(ptr[start + i]) * Double(curve[i])
                    ptr[start + i] = Int16(max(-32768.0, min(32767.0, scaled.rounded())))
                }
            }
        }
    }

    /// Smoothly ramps `node.volume` down to `0.0` over `durationMs` on an audio render queue using
    /// the cubic-Bezier envelope before calling `node.stop()`, then restores `node.volume = initialVolume`.
    public func fadeOutAndStop(
        node: AVAudioPlayerNode,
        engine: AVAudioEngine? = nil,
        stopEngine: Bool = false,
        resumeNodeAfterStop: Bool = false,
        steps: Int = 11,
        queue: DispatchQueue = AudioFadeEnvelope.renderQueue,
        completion: (@Sendable () -> Void)? = nil
    ) {
        let stepCount = max(2, steps)
        let stepDurationUs = UInt32(max(1_000, Int((durationMs * 1000.0 / Double(stepCount)).rounded())))
        let initialVolume = node.volume > 0 ? node.volume : 1.0
        let curve = gainCurve(sampleCount: stepCount + 1)
        queue.async {
            for idx in 1...stepCount {
                node.volume = initialVolume * curve[idx]
                usleep(stepDurationUs)
            }
            node.volume = 0.0
            node.stop()
            if stopEngine {
                engine?.stop()
            }
            node.volume = initialVolume
            if resumeNodeAfterStop, !stopEngine {
                node.play()
            }
            completion?()
        }
    }
}

public extension VoicePlayer {
    /// Smooth 55 ms cubic-Bezier fade-out flush on barge-in (zero audible click/pop).
    func fadeOutAndFlush(envelope: AudioFadeEnvelope = .defaultInterrupt, completion: (@Sendable () -> Void)? = nil) {
        guard started else {
            completion?()
            return
        }
        envelope.fadeOutAndStop(
            node: node,
            engine: engine,
            stopEngine: false,
            resumeNodeAfterStop: true,
            completion: completion
        )
    }

    /// Smooth 55 ms cubic-Bezier fade-out stop at end of turn / teardown.
    func fadeOutAndStop(envelope: AudioFadeEnvelope = .defaultInterrupt, completion: (@Sendable () -> Void)? = nil) {
        guard started else {
            completion?()
            return
        }
        started = false
        envelope.fadeOutAndStop(
            node: node,
            engine: engine,
            stopEngine: true,
            resumeNodeAfterStop: false,
            completion: completion
        )
    }
}

/// Pure, testable snapshot of the non-ducking / anti-audio-hijack VPIO configuration applied to `MicStreamer`.
public struct VpioAudioProtectionConfig: Equatable, Sendable {
    public let enableAdvancedDucking: Bool
    /// Raw Core Audio `AUVoiceIOOtherAudioDuckingLevel` (`kAUVoiceIOOtherAudioDuckingLevelMin == 10`).
    public let duckingLevelRaw: UInt32
    /// `kAUVoiceIOProperty_MuteOutput`: `false` (`0`) keeps processed microphone uplink active.
    public let muteProcessedUplink: Bool
    /// Zeroes `MicStreamer`'s own `AVAudioEngine.mainMixerNode.outputVolume` so capture-only VPIO
    /// never emits audio or hijacks playback routing from YouTube / OBS / music apps.
    public let zeroEngineOutputMixerVolume: Bool
    /// Skips VPIO when input or output uses a virtual/aggregate/OBS/BlackHole broadcast route so
    /// macOS HAL never re-clocks or steals streaming/system audio.
    public let skipVpioOnVirtualOrAggregateRoutes: Bool
}

/// Hardware acoustic echo cancellation (Apple VoiceProcessingIO) policy & safe fallback ladder.
/// Adopted from Jarhead's MIT `VoiceProcessingPolicy` pattern so `MicStreamer` enables macOS
/// hardware AEC when supported, uses `.min` ducking with `advancedDucking = false` so Kokoro/TTS
/// and YouTube/OBS/music system playback stay full volume (never ducked or hijacked),
/// and falls back cleanly to `"software-ducking-only"` on Bluetooth/virtual/OBS routes or hardware errors.
public struct VoiceProcessingPolicy: Equatable, Sendable {
    public static let vpioBackend = "voice-processing-io"
    public static let softwareDuckingBackend = "software-ducking-only"

    public enum StartRung: Equatable, Sendable {
        case voiceProcessingIO
        case plainPinnedDevice
        case plainSystemDefault

        public var usesVoiceProcessing: Bool { self == .voiceProcessingIO }

        public var backendName: String {
            usesVoiceProcessing ? VoiceProcessingPolicy.vpioBackend : VoiceProcessingPolicy.softwareDuckingBackend
        }
    }

    public var echoCancel: Bool
    public var advancedDucking: Bool
    public var agc: Bool
    public var bypass: Bool
    public var skipVirtualOrBroadcastRoutes: Bool

    public init(
        echoCancel: Bool = true,
        advancedDucking: Bool = false,
        agc: Bool = true,
        bypass: Bool = false,
        skipVirtualOrBroadcastRoutes: Bool = true
    ) {
        self.echoCancel = echoCancel
        self.advancedDucking = advancedDucking
        self.agc = agc
        self.bypass = bypass
        self.skipVirtualOrBroadcastRoutes = skipVirtualOrBroadcastRoutes
    }

    public static let aec = VoiceProcessingPolicy(echoCancel: true)
    public static let plain = VoiceProcessingPolicy(echoCancel: false)

    /// Explicit Core Audio / AVFoundation anti-ducking protection parameters derived from this policy.
    public var protectionConfig: VpioAudioProtectionConfig {
        let minDuckRaw: UInt32
        if #available(macOS 14.0, *) {
            minDuckRaw = AUVoiceIOOtherAudioDuckingLevel.min.rawValue
        } else {
            minDuckRaw = 10
        }
        return VpioAudioProtectionConfig(
            enableAdvancedDucking: advancedDucking,
            duckingLevelRaw: minDuckRaw,
            muteProcessedUplink: false,
            zeroEngineOutputMixerVolume: true,
            skipVpioOnVirtualOrAggregateRoutes: skipVirtualOrBroadcastRoutes
        )
    }

    /// Ordered start ladder: tries VoiceProcessingIO hardware AEC first unless disabled or on a
    /// Bluetooth or virtual/OBS/aggregate route (where VPIO forces low-bitrate HFP/SCO or steals
    /// macOS system/OBS audio), then falls back to plain capture.
    public func attempts(
        hasExplicitDevice: Bool,
        isBluetoothRoute: Bool,
        isVirtualOrBroadcastRoute: Bool = false,
        hasSpeakers: Bool = true
    ) -> [StartRung] {
        var rungs: [StartRung] = []
        let allowVpio = echoCancel
            && hasSpeakers  // without them there is no echo, and the filter doesn't start
            && !isBluetoothRoute
            && !(skipVirtualOrBroadcastRoutes && isVirtualOrBroadcastRoute)
        if allowVpio {
            rungs.append(.voiceProcessingIO)
        }
        if hasExplicitDevice {
            rungs.append(.plainPinnedDevice)
        }
        rungs.append(.plainSystemDefault)
        return rungs
    }
}

/// The microphone stream `AppState` drives. `MicStreamer` is the real one;
/// tests substitute a fake that records calls and feeds synthetic PCM.
public protocol MicrophoneStreaming: AnyObject {
    var onChunk: ((Data) -> Void)? { get set }
    var onLevel: ((Double) -> Void)? { get set }
    var onBands: (([Double]) -> Void)? { get set }
    var onVqeBackendChanged: ((String) -> Void)? { get set }
    var vqeBackend: String { get }
    var deviceID: UInt32? { get set }
    func start() throws
    func stop()
    /// Non-blocking start (dispatches Core Audio / VPIO setup off the main thread on real `MicStreamer`).
    /// Fake/test mics inherit the synchronous default so unit tests stay 100% deterministic.
    func startAsync(_ completion: @escaping @Sendable (Error?) -> Void)
    /// Non-blocking stop (dispatches Core Audio / VPIO teardown off the main thread on real `MicStreamer`).
    func stopAsync()
    /// Closes and reopens a microphone that says it is running but has gone silent.
    func restartAsync(_ completion: @escaping @Sendable (Error?) -> Void)
    /// macOS hasn't asked the person yet whether this may open. A pretend one in a test never makes macOS ask.
    var isUnasked: Bool { get }
    /// macOS asks them. Nothing opens.
    func ask()
}

public extension MicrophoneStreaming {
    var isUnasked: Bool { false }
    func ask() {}

    var onBands: (([Double]) -> Void)? {
        get { nil }
        set {}
    }

    var onVqeBackendChanged: ((String) -> Void)? {
        get { nil }
        set {}
    }

    var vqeBackend: String { VoiceProcessingPolicy.softwareDuckingBackend }

    func startAsync(_ completion: @escaping @Sendable (Error?) -> Void) {
        do {
            try start()
            completion(nil)
        } catch {
            completion(error)
        }
    }

    func stopAsync() {
        stop()
    }

    func restartAsync(_ completion: @escaping @Sendable (Error?) -> Void) {
        stop()
        startAsync(completion)
    }
}

/// Microphone -> 24 kHz mono PCM16 chunks with Apple VoiceProcessingIO hardware AEC and safe fallback.
/// Starting it opens the mic (and may prompt for permission); nothing starts it until the user holds the talk key.
public final class MicStreamer: MicrophoneStreaming, @unchecked Sendable {
    var engine = AVAudioEngine()  // used only on `engineQueue`
    var converter: PCMConverter?
    var chunker = PCMChunker()
    public var onChunk: ((Data) -> Void)?
    public var onLevel: ((Double) -> Void)?
    public var onBands: (([Double]) -> Void)?
    public var onVqeBackendChanged: ((String) -> Void)?
    private let engineQueue = DispatchQueue(label: "ai.xdive.mic-engine", qos: .userInitiated)
    private let stateLock = NSLock()
    private var _running = false
    private var _vqeBackend: String = VoiceProcessingPolicy.softwareDuckingBackend
    private var _opGeneration: UInt64 = 0
    /// Others who hear this one microphone (dictation in an agent's card). A second engine beside it hears only the
    /// Mac's raw, very quiet channels. The microphone stays open while the app or any listener needs it.
    private var listeners: [UUID: ([Int16]) -> Void] = [:]
    /// The device the running engine was opened on. Touched only on `engineQueue`.
    private var openDeviceID: UInt32?
    /// Hears the first words while voice processing opens (2 to 3 s on a Mac's own microphone).
    private let opening = OpeningMicrophone()
    /// The app asked for the microphone and has not closed it.
    private var appWants = false
    /// A test puts something else here, so no real microphone opens.
    var opens: (MicStreamer, UInt32?) throws -> Void = { try $0.startOnEngineQueue(deviceID: $1) }
    /// One sound at a time through the converter output, level meter and chunker.
    private let deliverLock = NSLock()
    public var running: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _running
    }
    public var vqeBackend: String {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _vqeBackend
    }
    public var voiceProcessingPolicy: VoiceProcessingPolicy = .aec
    /// Core Audio device to open; nil = the system default input.
    public var deviceID: UInt32?

    public init() {}

    public static var permission: AVAuthorizationStatus { AVCaptureDevice.authorizationStatus(for: .audio) }
    public var isUnasked: Bool { Self.permission == .notDetermined }
    public func ask() { AVCaptureDevice.requestAccess(for: .audio) { _ in } }

    public func startAsync(_ completion: @escaping @Sendable (Error?) -> Void) {
        stateLock.withLock { appWants = true }
        openAsync(reopen: false, completion)
    }

    public func restartAsync(_ completion: @escaping @Sendable (Error?) -> Void) {
        openAsync(reopen: true, completion)
    }

    /// Hears this microphone too, opening it when the app has not. Call the returned closure when done.
    public func listen(
        _ onSamples: @escaping ([Int16]) -> Void, failed: @escaping @Sendable (Error) -> Void
    ) -> () -> Void {
        let id = UUID()
        let appOpensIt = stateLock.withLock {
            listeners[id] = onSamples
            return appWants
        }
        if !appOpensIt { openAsync(reopen: false) { if let error = $0 { failed(error) } } }
        return { [weak self] in
            guard let self else { return }
            let unused = self.stateLock.withLock {
                self.listeners[id] = nil
                return !self.appWants && self.listeners.isEmpty
            }
            if unused { self.closeAsync() }
        }
    }

    /// The app no longer needs the microphone. True when a listener still does: it stays open for them.
    private func keepOpenForListeners() -> Bool {
        let needed = stateLock.withLock {
            appWants = false
            return !listeners.isEmpty
        }
        if needed { engineQueue.async { [weak self] in self?.flushTail() } }
        return needed
    }

    private func flushTail() {
        if let tail = chunker.flush() { onChunk?(tail) }
    }

    private func openAsync(reopen: Bool, _ completion: @escaping @Sendable (Error?) -> Void) {
        stateLock.lock()
        _opGeneration &+= 1
        let gen = _opGeneration
        let targetDeviceID = deviceID
        let alreadyOpen = _running && !reopen
        stateLock.unlock()
        if !alreadyOpen { hearWhileOpening(targetDeviceID) }
        if reopen {
            engineQueue.async { [weak self] in
                if let self, self.isLatest(gen) { self.stopOnEngineQueue() }
            }
        }
        // A reopen waits a moment: macOS can refuse a microphone opened the instant it closed.
        engineQueue.asyncAfter(deadline: .now() + (reopen ? 0.3 : 0)) { [weak self] in
            guard let self else { return DispatchQueue.main.async { completion(nil) } }
            self.openNow(gen, targetDeviceID, again: 2, completion)
        }
    }

    /// macOS can change its sound setup in the middle of a start, for example when another app begins to play, and refuses that one.
    /// So a refused start is tried again before anybody hears that the microphone didn't open.
    private func openNow(_ gen: UInt64, _ targetDeviceID: UInt32?, again: Int, _ completion: @escaping @Sendable (Error?) -> Void) {
        guard isLatest(gen) else { return DispatchQueue.main.async { completion(nil) } }
        do {
            if !running { hearWhileOpening(targetDeviceID) }  // it closed after this start was asked for
            try opens(self, targetDeviceID)
            DispatchQueue.main.async { completion(nil) }
        } catch {
            if again > 0, isLatest(gen) {
                engineQueue.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                    guard let self else { return DispatchQueue.main.async { completion(nil) } }
                    self.openNow(gen, targetDeviceID, again: again - 1, completion)
                }
                return
            }
            // When something newer was asked for meanwhile, this failure changes nothing any more.
            let counts = stateLock.withLock {
                if _opGeneration == gen { appWants = false }
                return _opGeneration == gen
            }
            if counts { opening.stop() }
            DispatchQueue.main.async { completion(counts ? error : nil) }
        }
    }

    /// The last request wins: when a start follows this stop at once (push to talk or dictation
    /// into Live), the open microphone is handed over instead of closed and reopened. macOS can
    /// refuse that instant reopen, which left Live on with a dead microphone.
    public func stopAsync() {
        if !keepOpenForListeners() { closeAsync() }
    }

    private func closeAsync() {
        opening.stop()
        stateLock.lock()
        _opGeneration &+= 1
        let gen = _opGeneration
        stateLock.unlock()
        // The short wait lets a start that follows at once find the microphone still open.
        engineQueue.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            if let self, self.isLatest(gen) { self.stopOnEngineQueue() }
        }
    }

    private func hearWhileOpening(_ device: UInt32?) {
        guard voiceProcessingPolicy.echoCancel else { return }
        opening.start(deviceID: device) { [weak self] samples in self?.deliver(samples) }
    }

    /// True while no newer start or stop has been asked for.
    private func isLatest(_ gen: UInt64) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _opGeneration == gen
    }

    public func start() throws {
        stateLock.lock()
        appWants = true
        _opGeneration &+= 1
        let targetDeviceID = deviceID
        stateLock.unlock()
        try engineQueue.sync {
            try startOnEngineQueue(deviceID: targetDeviceID)
        }
    }

    private func startOnEngineQueue(deviceID targetDeviceID: UInt32?) throws {
        if running {
            if engine.isRunning && openDeviceID == targetDeviceID { return }
            stopOnEngineQueue()  // another device was picked, or macOS stopped the engine itself
        }
        let isBT = Self.isBluetoothAudioRoute(inputDeviceID: targetDeviceID)
        let isVirtual = Self.isVirtualOrBroadcastAudioRoute(inputDeviceID: targetDeviceID)
        let rungs = voiceProcessingPolicy.attempts(
            hasExplicitDevice: targetDeviceID != nil,
            isBluetoothRoute: isBT,
            isVirtualOrBroadcastRoute: isVirtual,
            hasSpeakers: Self.defaultAudioDeviceID(input: false) != 0
        )
        var lastError: Error?
        for rung in rungs {
            do {
                try startRung(rung, deviceID: targetDeviceID)
                stateLock.lock()
                _running = true
                openDeviceID = targetDeviceID
                let nextBackend = rung.backendName
                let changed = (_vqeBackend != nextBackend)
                if changed { _vqeBackend = nextBackend }
                stateLock.unlock()
                onVqeBackendChanged?(nextBackend)
                return
            } catch {
                lastError = error
                letGoOfEngine()
            }
        }
        stateLock.lock()
        _vqeBackend = VoiceProcessingPolicy.softwareDuckingBackend
        stateLock.unlock()
        onVqeBackendChanged?(VoiceProcessingPolicy.softwareDuckingBackend)
        throw lastError ?? NSError(domain: "XdiveClient.Audio", code: 1, userInfo: [NSLocalizedDescriptionKey: "microphone start failed"])
    }

    private func startRung(_ rung: VoiceProcessingPolicy.StartRung, deviceID targetDeviceID: UInt32?) throws {
        let input = engine.inputNode
        switch rung {
        case .voiceProcessingIO:
            if !input.isVoiceProcessingEnabled {
                try input.setVoiceProcessingEnabled(true)
            }
            applyVoiceProcessingKnobs(to: input)
            if var id = targetDeviceID, let unit = input.audioUnit, id != Self.defaultAudioDeviceID(input: true) {
                let status = AudioUnitSetProperty(
                    unit,
                    kAudioOutputUnitProperty_CurrentDevice,
                    kAudioUnitScope_Global,
                    0,
                    &id,
                    UInt32(MemoryLayout<UInt32>.size)
                )
                if status != noErr {
                    throw NSError(
                        domain: NSOSStatusErrorDomain,
                        code: Int(status),
                        userInfo: [NSLocalizedDescriptionKey: "VPIO refused pinned input device (\(status))"]
                    )
                }
            }
            let fmt = input.outputFormat(forBus: 0)
            guard Self.hasSound(fmt), Self.hasSound(input.inputFormat(forBus: 0)) else { throw Self.noMicrophone }
            Self.plays(engine, at: fmt.sampleRate)
            converter = PCMConverter(from: fmt)
            // Use `format: nil` under VoiceProcessingIO so Core Audio matches the active VPIO bus format cleanly.
            input.installTap(onBus: 0, bufferSize: 1024, format: nil) { [weak self] buf, _ in self?.handle(buf) }
            engine.prepare()
            // Re-assert non-ducking knobs after prepare() so Core Audio HAL locks in zero advanced ducking.
            applyVoiceProcessingKnobs(to: input)
            try engine.start()

        case .plainPinnedDevice, .plainSystemDefault:
            if input.isVoiceProcessingEnabled {
                try? input.setVoiceProcessingEnabled(false)
            }
            if rung == .plainPinnedDevice, var id = targetDeviceID, let unit = input.audioUnit {
                // A device that vanished since Settings listed it: keep the default.
                _ = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                         &id, UInt32(MemoryLayout<UInt32>.size))
            }
            guard let fmt = Self.tapFormat(hardware: input.inputFormat(forBus: 0)) else { throw Self.noMicrophone }
            converter = PCMConverter(from: fmt)
            input.installTap(onBus: 0, bufferSize: 1024, format: fmt) { [weak self] buf, _ in self?.handle(buf) }
            try engine.start()
        }
    }

    /// The echo filter refuses to start (-10875) unless what it plays and what it hears run at one rate. A new engine plays
    /// at 44,100 and a MacBook hears at 48,000, so the first press after xDive opened said that the microphone didn't open.
    static func plays(_ engine: AVAudioEngine, at rate: Double) {
        let channels: AVAudioChannelCount = engine.outputNode.outputFormat(forBus: 0).channelCount == 1 ? 1 : 2
        engine.connect(engine.mainMixerNode, to: engine.outputNode, format: AVAudioFormat(standardFormatWithSampleRate: rate, channels: channels))
    }

    private func applyVoiceProcessingKnobs(to input: AVAudioInputNode) {
        let protection = voiceProcessingPolicy.protectionConfig
        if #available(macOS 14.0, *) {
            var cfg = AVAudioVoiceProcessingOtherAudioDuckingConfiguration()
            cfg.enableAdvancedDucking = ObjCBool(protection.enableAdvancedDucking)
            cfg.duckingLevel = .min
            input.voiceProcessingOtherAudioDuckingConfiguration = cfg
        }
        if let unit = input.audioUnit {
            if #available(macOS 14.0, *) {
                var auCfg = AUVoiceIOOtherAudioDuckingConfiguration(
                    mEnableAdvancedDucking: DarwinBoolean(protection.enableAdvancedDucking),
                    mDuckingLevel: .min
                )
                _ = AudioUnitSetProperty(
                    unit,
                    kAUVoiceIOProperty_OtherAudioDuckingConfiguration,
                    kAudioUnitScope_Global,
                    0,
                    &auCfg,
                    UInt32(MemoryLayout<AUVoiceIOOtherAudioDuckingConfiguration>.size)
                )
            }
            var muteUplink: UInt32 = protection.muteProcessedUplink ? 1 : 0
            _ = AudioUnitSetProperty(
                unit,
                kAUVoiceIOProperty_MuteOutput,
                kAudioUnitScope_Global,
                0,
                &muteUplink,
                UInt32(MemoryLayout<UInt32>.size)
            )
        }
        if protection.zeroEngineOutputMixerVolume {
            engine.mainMixerNode.outputVolume = 0.0
        }
        input.isVoiceProcessingAGCEnabled = voiceProcessingPolicy.agc
        input.isVoiceProcessingBypassed = voiceProcessingPolicy.bypass
    }

    /// Takes the echo filter out at once, so macOS turns nobody down while the microphone is closed. The next start gets a new
    /// engine: this one would go on playing at the rate, and on the speakers, it was opened with.
    func letGoOfEngine() {
        let input = engine.inputNode
        input.removeTap(onBus: 0)
        engine.stop()
        if input.isVoiceProcessingEnabled {
            try? input.setVoiceProcessingEnabled(false)
        }
        engine.reset()
        engine = AVAudioEngine()
    }

    /// Read-only Core Audio query to detect Bluetooth input/output routes without mutating any OS/OBS routing.
    static func isBluetoothAudioRoute(inputDeviceID: UInt32?) -> Bool {
        let inID = inputDeviceID ?? defaultAudioDeviceID(input: true)
        let outID = defaultAudioDeviceID(input: false)
        return isBluetoothDevice(inID) || isBluetoothDevice(outID)
    }

    /// Read-only Core Audio query to detect virtual / aggregate broadcast devices (OBS, BlackHole,
    /// Loopback, Multi-Output Aggregate) where Apple VPIO hijacks or ducks system audio.
    static func isVirtualOrBroadcastAudioRoute(inputDeviceID: UInt32?) -> Bool {
        let inID = inputDeviceID ?? defaultAudioDeviceID(input: true)
        let outID = defaultAudioDeviceID(input: false)
        return isVirtualOrAggregateDevice(inID) || isVirtualOrAggregateDevice(outID)
    }

    static func isVirtualOrAggregateTransport(_ transport: UInt32) -> Bool {
        transport == kAudioDeviceTransportTypeVirtual || transport == kAudioDeviceTransportTypeAggregate
    }

    private static func defaultAudioDeviceID(input: Bool) -> AudioDeviceID {
        var dev = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: input ? kAudioHardwarePropertyDefaultInputDevice : kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &dev)
        return status == noErr ? dev : 0
    }

    private static func isBluetoothDevice(_ deviceID: AudioDeviceID) -> Bool {
        guard let transport = deviceTransportType(deviceID) else { return false }
        return transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE
    }

    private static func isVirtualOrAggregateDevice(_ deviceID: AudioDeviceID) -> Bool {
        guard let transport = deviceTransportType(deviceID) else { return false }
        return isVirtualOrAggregateTransport(transport)
    }

    private static func deviceTransportType(_ deviceID: AudioDeviceID) -> UInt32? {
        guard deviceID != 0 else { return nil }
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &transport) == noErr else {
            return nil
        }
        return transport
    }

    /// The format the microphone tap is installed with: the input hardware's
    /// own (public #1207). After a switch to the saved device, the node's
    /// output format can still carry the output device's rate (44.1 kHz with
    /// the input at 48 kHz), and installTap then raises "format mismatch" and
    /// the mic never starts. `PCMConverter` resamples either way.
    /// Nil when the hardware reports none, as on a Mac without a microphone, or while macOS is too busy to open it: installTap
    /// then ends the whole app ("Input HW format is invalid"), whatever format it is given.
    static func tapFormat(hardware: AVAudioFormat) -> AVAudioFormat? { hasSound(hardware) ? hardware : nil }

    static func hasSound(_ format: AVAudioFormat) -> Bool { format.sampleRate > 0 && format.channelCount > 0 }

    private static let noMicrophone = NSError(domain: "XdiveClient.Audio", code: 2, userInfo: [
        NSLocalizedDescriptionKey: "macOS gives no sound from a microphone right now. Check it in System Settings > Sound > Input, then try again."])

    public func stop() {
        if keepOpenForListeners() { return }
        opening.stop()
        stateLock.lock()
        _opGeneration &+= 1
        stateLock.unlock()
        engineQueue.sync {
            stopOnEngineQueue()
        }
    }

    private func stopOnEngineQueue() {
        guard running else { return }
        letGoOfEngine()
        stateLock.lock()
        _running = false
        stateLock.unlock()
        flushTail()
    }

    /// Public so tests can feed generated buffers without a microphone.
    public func handle(_ buf: AVAudioPCMBuffer) {
        if converter == nil || converter?.inputFormat != buf.format {
            converter = PCMConverter(from: buf.format)
        }
        guard let samples = converter?.convert(buf), !samples.isEmpty else { return }
        opening.stop()  // the engine hears now: the quick microphone hands over
        deliver(samples)
    }

    private func deliver(_ samples: [Int16]) {
        deliverLock.lock()
        defer { deliverLock.unlock() }
        let (others, appHears) = stateLock.withLock { (Array(listeners.values), appWants || listeners.isEmpty) }
        others.forEach { $0(samples) }
        guard appHears else { return }
        onLevel?(AudioLevel.instantLevel(samples))
        if let onBands {
            onBands(AudioLevel.spectralBands(samples, sampleRate: PCMConverter.outputFormat.sampleRate))
        }
        for c in chunker.push(samples) { onChunk?(c) }
    }
}

public extension MicStreamer {
    /// Dictation in an agent's card hears this microphone instead of opening its own.
    var dictationInput: DictationInput {
        DictationInput { [self] hear, failed in
            listen({ samples in
                guard let buffer = PCMConverter.floatBuffer(samples) else { return }
                hear(buffer)
            }, failed: failed)
        }
    }
}

/// A plain capture that starts in a fraction of a second and, unlike a second `AVAudioEngine`,
/// keeps running while macOS builds the voice-processing device. `MicStreamer` listens to it only
/// until its own engine delivers sound.
final class OpeningMicrophone: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let queue = DispatchQueue(label: "ai.xdive.opening-microphone", qos: .userInteractive)
    private let lock = NSLock()
    private var run: UInt64 = 0
    private var onSamples: (([Int16]) -> Void)?
    private var session: AVCaptureSession?  // touched only on `queue`

    /// Does nothing while it already listens.
    func start(deviceID: UInt32?, onSamples: @escaping ([Int16]) -> Void) {
        guard MicStreamer.permission == .authorized else { return }
        lock.lock()
        guard self.onSamples == nil else { return lock.unlock() }
        run &+= 1
        let current = run
        self.onSamples = onSamples
        lock.unlock()
        queue.async { [self] in
            session?.stopRunning()
            session = nil
            guard isCurrent(current),
                  let device = Self.captureDevice(deviceID),
                  let input = try? AVCaptureDeviceInput(device: device) else { return }
            let opened = AVCaptureSession()
            let output = AVCaptureAudioDataOutput()
            let format = PCMConverter.outputFormat
            output.audioSettings = [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: format.sampleRate,
                AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ]
            guard opened.canAddInput(input), opened.canAddOutput(output) else { return }
            opened.addInput(input)
            opened.addOutput(output)
            output.setSampleBufferDelegate(self, queue: queue)
            session = opened
            opened.startRunning()
        }
    }

    /// Silent at once; the capture itself closes on its own queue. Cheap when nothing is open.
    func stop() {
        lock.lock()
        let wasOpen = onSamples != nil
        onSamples = nil
        if wasOpen { run &+= 1 }
        lock.unlock()
        guard wasOpen else { return }
        queue.async { [self] in
            session?.stopRunning()
            session = nil
        }
    }

    private func isCurrent(_ value: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return run == value
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput buffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        lock.lock()
        let deliver = onSamples
        lock.unlock()
        guard let deliver, let block = CMSampleBufferGetDataBuffer(buffer) else { return }
        var samples = [Int16](repeating: 0, count: CMBlockBufferGetDataLength(block) / 2)
        guard !samples.isEmpty,
              CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: samples.count * 2, destination: &samples) == noErr
        else { return }
        deliver(samples)
    }

    private static func captureDevice(_ deviceID: UInt32?) -> AVCaptureDevice? {
        guard let deviceID else { return .default(for: .audio) }
        var uid: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &uid) == noErr,
              let uid = uid?.takeRetainedValue() else { return .default(for: .audio) }
        return AVCaptureDevice(uniqueID: uid as String) ?? .default(for: .audio)
    }
}

/// Watches whether PCM is still arriving while capture is active. Pure and
/// clock-injected so tests can drive stalls and recoveries without waiting.
/// Any PCM counts, including silence: only missing callbacks are a stall.
public struct MicrophoneAudioWatch: Equatable, Sendable {
    public static let defaultTimeout: TimeInterval = 2.0
    public let timeout: TimeInterval
    private var startedAt: TimeInterval?
    private var lastPCM: TimeInterval?
    private var warned = false

    public init(timeout: TimeInterval = Self.defaultTimeout) { self.timeout = timeout }

    public var isActive: Bool { startedAt != nil }

    public mutating func start(now: TimeInterval) {
        startedAt = now
        lastPCM = nil
        warned = false
    }

    public mutating func stop() {
        startedAt = nil
        lastPCM = nil
        warned = false
    }

    /// A PCM callback arrived. Returns true when this ends a stall that was
    /// already warned about, so the caller can clear the warning once.
    @discardableResult
    public mutating func pcm(now: TimeInterval) -> Bool {
        guard startedAt != nil else { return false }
        lastPCM = now
        let recovered = warned
        warned = false
        return recovered
    }

    /// While a warned stall goes on: seconds since the last PCM (or since
    /// capture started). nil when there is no warned stall.
    public func stalledFor(now: TimeInterval) -> TimeInterval? {
        guard let start = startedAt, warned else { return nil }
        return now - (lastPCM ?? start)
    }

    /// True once per stall, when no PCM arrived for `timeout` seconds since
    /// capture started or the last callback.
    public mutating func check(now: TimeInterval) -> Bool {
        guard let start = startedAt, !warned else { return false }
        guard now - (lastPCM ?? start) >= timeout else { return false }
        warned = true
        return true
    }
}
