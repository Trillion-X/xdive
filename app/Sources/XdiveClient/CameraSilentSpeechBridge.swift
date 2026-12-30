import Combine
import CoreGraphics
import CoreImage
import CoreVideo
import Foundation
import ImageIO
import SharedCameraBus
import Vision
import XdiveCore

// MARK: - Mouth geometry and activity

public struct MouthLandmarkGeometry: Codable, Equatable, Sendable {
    public let aspectRatio: Double
    public let apertureRatio: Double

    /// The outer lip's longest chord is the mouth axis. Measure both heights across that
    /// axis so an in-plane head tilt does not register as the mouth opening.
    public static func measure(outerLips: [CGPoint], innerLips: [CGPoint]) -> Self? {
        guard outerLips.count >= 3, innerLips.count >= 2,
              (outerLips + innerLips).allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else { return nil }

        var axis = CGPoint.zero
        var width: CGFloat = 0
        for (index, first) in outerLips.enumerated() {
            for second in outerLips.dropFirst(index + 1) {
                let dx = second.x - first.x
                let dy = second.y - first.y
                let length = hypot(dx, dy)
                if length > width {
                    axis = CGPoint(x: dx, y: dy)
                    width = length
                }
            }
        }
        guard width.isFinite, width > 0 else { return nil }
        let normal = CGPoint(x: -axis.y / width, y: axis.x / width)
        func height(_ points: [CGPoint]) -> CGFloat {
            let projections = points.map { normal.x * $0.x + normal.y * $0.y }
            return (projections.max() ?? 0) - (projections.min() ?? 0)
        }
        return Self(
            aspectRatio: Double(height(outerLips) / width),
            apertureRatio: Double(height(innerLips) / width)
        )
    }
}

public struct LipActivitySegmenter: Sendable {
    public struct Update: Equatable, Sendable {
        public let isMoving: Bool
        public let speechStarted: Bool
        public let speechEnded: Bool
        public let apertureDelta: Double
    }

    // Timestamp windows are in milliseconds and ratios are relative to mouth width.
    static let maximumFrameGapMs = 450.0
    private static let onsetWindowMs = 160.0
    private static let offsetWindowMs = 240.0
    private static let maximumSpeechMs = 3_000.0
    private static let movementThreshold = 0.018

    private var lastSample: (timestampMs: Double, geometry: MouthLandmarkGeometry)?
    private var firstMovementMs: Double?
    private var lastMovementMs: Double?
    private var speechStartMs: Double?

    public init() {}

    public mutating func ingest(_ geometry: MouthLandmarkGeometry?, timestampMs: Double) -> Update {
        let still = Update(isMoving: false, speechStarted: false, speechEnded: false, apertureDelta: 0)
        guard let geometry, timestampMs.isFinite else {
            self = Self()
            return still
        }
        if let previous = lastSample, timestampMs <= previous.timestampMs { return still }
        guard let previous = lastSample, timestampMs - previous.timestampMs <= Self.maximumFrameGapMs else {
            self = Self()
            lastSample = (timestampMs, geometry)
            return still
        }
        lastSample = (timestampMs, geometry)

        let delta = abs(geometry.apertureRatio - previous.geometry.apertureRatio)
        let aspectDelta = abs(geometry.aspectRatio - previous.geometry.aspectRatio)
        let moving = max(delta, aspectDelta) >= Self.movementThreshold
        var started = false
        var ended = false

        if let startMs = speechStartMs, let lastMovementMs {
            if timestampMs - startMs >= Self.maximumSpeechMs ||
                timestampMs - lastMovementMs >= Self.offsetWindowMs {
                speechStartMs = nil
                firstMovementMs = moving ? timestampMs : nil
                self.lastMovementMs = nil
                ended = true
            } else if moving {
                self.lastMovementMs = timestampMs
            }
        } else if moving {
            if let firstMovementMs, timestampMs - firstMovementMs <= Self.onsetWindowMs {
                speechStartMs = firstMovementMs
                lastMovementMs = timestampMs
                self.firstMovementMs = nil
                started = true
            } else {
                firstMovementMs = timestampMs
            }
        }
        return Update(isMoving: moving, speechStarted: started, speechEnded: ended, apertureDelta: delta)
    }
}

// MARK: - BYO provider contract

public struct SilentSpeechProviderConfig: Decodable, Equatable, Sendable {
    public struct Provider: Decodable, Equatable, Sendable {
        public enum Kind: String, Decodable, Equatable, Sendable { case local, http }

        public let id: String
        public let kind: Kind
        public let endpoint: URL?
        /// Calibrated score = clamp(raw confidence × scale + bias, 0...1).
        public let confidenceScale: Double
        public let confidenceBias: Double
        public let weight: Double

        public init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            id = try fields.decode(String.self, forKey: .id)
            kind = try fields.decode(Kind.self, forKey: .kind)
            endpoint = try fields.decodeIfPresent(URL.self, forKey: .endpoint)
            confidenceScale = try fields.decodeIfPresent(Double.self, forKey: .confidenceScale) ?? 1
            confidenceBias = try fields.decodeIfPresent(Double.self, forKey: .confidenceBias) ?? 0
            weight = try fields.decodeIfPresent(Double.self, forKey: .weight) ?? 1

            let isHTTP = endpoint.map {
                ["http", "https"].contains($0.scheme?.lowercased() ?? "") &&
                    $0.host != nil && $0.user == nil && $0.password == nil
            } ?? false
            guard !id.isEmpty, id == id.trimmingCharacters(in: .whitespacesAndNewlines),
                  confidenceScale.isFinite, confidenceScale > 0,
                  confidenceBias.isFinite, weight.isFinite, weight > 0,
                  (kind == .http ? isHTTP : endpoint == nil) else {
                throw DecodingError.dataCorruptedError(forKey: .id, in: fields, debugDescription: "Invalid silent-speech provider")
            }
        }

        private enum CodingKeys: String, CodingKey {
            case id, kind, endpoint, confidenceScale, confidenceBias, weight
        }
    }

    public static let schema = "silent-speech-providers.v1"
    public static var defaultFileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".xdive/silent-speech-providers.json")
    }
    public static let disabled = Self(providers: [], confidenceThreshold: 0.8)

    public let providers: [Provider]
    public let confidenceThreshold: Double

    private init(providers: [Provider], confidenceThreshold: Double) {
        self.providers = providers
        self.confidenceThreshold = confidenceThreshold
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let schema = try fields.decode(String.self, forKey: .schema)
        guard schema == Self.schema else {
            throw DecodingError.dataCorruptedError(forKey: .schema, in: fields, debugDescription: "Unsupported silent-speech schema")
        }
        providers = try fields.decode([Provider].self, forKey: .providers)
        confidenceThreshold = try fields.decodeIfPresent(Double.self, forKey: .confidenceThreshold) ?? 0.8
        guard Set(providers.map(\.id)).count == providers.count,
              confidenceThreshold.isFinite, confidenceThreshold > 0, confidenceThreshold <= 1 else {
            throw DecodingError.dataCorruptedError(forKey: .providers, in: fields, debugDescription: "Duplicate provider ID or invalid confidence threshold")
        }
    }

    public static func load(from url: URL = defaultFileURL) -> Self {
        guard let data = try? Data(contentsOf: url),
              let config = try? JSONDecoder().decode(Self.self, from: data) else { return .disabled }
        return config
    }

    private enum CodingKeys: String, CodingKey { case schema, providers, confidenceThreshold }
}

public struct SilentSpeechHypothesis: Codable, Equatable, Sendable {
    public let text: String
    public let confidence: Double

    public init(text: String, confidence: Double) {
        self.text = text
        self.confidence = confidence
    }
}

public struct CameraSilentSpeechRequest: Encodable, Sendable {
    public struct Frame: Encodable, Sendable {
        public let timestampMs: Double
        public let geometry: MouthLandmarkGeometry
        /// Base64 in JSON. Upright, tightly cropped around the mouth.
        public let jpeg: Data
    }

    public let schema = "silent-speech-camera-request.v1"
    public let sourceID: String
    public let frames: [Frame]
    public let vocabularyHints: [String]
}

public enum SilentSpeechNBestFusion {
    public struct Result: Sendable {
        public let provider: SilentSpeechProviderConfig.Provider
        public let hypotheses: [SilentSpeechHypothesis]

        public init(provider: SilentSpeechProviderConfig.Provider, hypotheses: [SilentSpeechHypothesis]) {
            self.provider = provider
            self.hypotheses = hypotheses
        }
    }

    /// Average calibrated scores across responding providers, with a missing phrase contributing
    /// zero. Hints break ties among eligible phrases and never raise a score past the threshold.
    public static func fuse(
        _ results: [Result],
        vocabularyHints: [String] = [],
        confidenceThreshold: Double = 0.8
    ) -> SilentSpeechMatch? {
        guard confidenceThreshold.isFinite, confidenceThreshold > 0, confidenceThreshold <= 1,
              let maximumWeight = results.map(\.provider.weight).max() else { return nil }
        let hints = Set(vocabularyHints.map(normalize))
        var scores: [String: Double] = [:]
        var displays: [String: SilentSpeechHypothesis] = [:]
        var totalWeight = 0.0

        for result in results.sorted(by: { $0.provider.id < $1.provider.id }) {
            let provider = result.provider
            let weight = provider.weight / maximumWeight
            totalWeight += weight
            var bestByPhrase: [String: SilentSpeechHypothesis] = [:]
            for hypothesis in result.hypotheses {
                let phrase = normalize(hypothesis.text)
                guard !phrase.isEmpty, hypothesis.confidence.isFinite,
                      (0...1).contains(hypothesis.confidence) else { continue }
                let score = min(1, max(0, hypothesis.confidence * provider.confidenceScale + provider.confidenceBias))
                let candidate = SilentSpeechHypothesis(
                    text: hypothesis.text.split(whereSeparator: \.isWhitespace).joined(separator: " "),
                    confidence: score
                )
                if preferred(candidate, over: bestByPhrase[phrase]) { bestByPhrase[phrase] = candidate }
            }

            for (phrase, hypothesis) in bestByPhrase {
                let contribution = weight * hypothesis.confidence
                scores[phrase, default: 0] += contribution
                let display = SilentSpeechHypothesis(text: hypothesis.text, confidence: contribution)
                if preferred(display, over: displays[phrase]) { displays[phrase] = display }
            }
        }

        let winner = scores.keys.min { lhs, rhs in
            let left = scores[lhs, default: 0]
            let right = scores[rhs, default: 0]
            if left != right { return left > right }
            if hints.contains(lhs) != hints.contains(rhs) { return hints.contains(lhs) }
            return lhs < rhs
        }
        guard let winner, let display = displays[winner] else { return nil }
        let confidence = min(1, scores[winner, default: 0] / totalWeight)
        guard confidence >= confidenceThreshold else { return nil }
        return SilentSpeechMatch(word: display.text, confidence: confidence, distance: 1 - confidence)
    }

    private static func normalize(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            .lowercased().precomposedStringWithCanonicalMapping
    }

    private static func preferred(_ candidate: SilentSpeechHypothesis, over current: SilentSpeechHypothesis?) -> Bool {
        guard let current else { return true }
        if candidate.confidence != current.confidence { return candidate.confidence > current.confidence }
        return candidate.text < current.text
    }
}

/// HTTP adapters accept a JSON CameraSilentSpeechRequest and return {"hypotheses": [{ "text": ..., "confidence": ... }]}.
private final class CameraSilentSpeechHTTP: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private struct Response: Decodable { let hypotheses: [SilentSpeechHypothesis] }

    static let shared = CameraSilentSpeechHTTP()

    func recognize(_ body: Data, endpoint: URL) async throws -> [SilentSpeechHypothesis] {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 5
        config.timeoutIntervalForResource = 5
        config.httpShouldSetCookies = false
        let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        var data = Data()
        for try await byte in bytes {
            guard data.count < 65_536 else { throw URLError(.dataLengthExceedsMaximum) }
            data.append(byte)
        }
        return try JSONDecoder().decode(Response.self, from: data).hypotheses
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

// MARK: - Camera capture and bridge

private final class CameraSilentSpeechVision {
    private let context = CIContext()

    func frame(_ packet: CameraFramePacket) throws -> CameraSilentSpeechRequest.Frame? {
        let handler = VNImageRequestHandler(cvPixelBuffer: packet.pixelBuffer, orientation: .up)
        let request = VNDetectFaceLandmarksRequest()
        try handler.perform([request])
        guard let faces = request.results, faces.count == 1, let face = faces.first,
              let outerLips = face.landmarks?.outerLips, let innerLips = face.landmarks?.innerLips else { return nil }

        let size = CGSize(width: CGFloat(packet.width), height: CGFloat(packet.height))
        let outer = outerLips.pointsInImage(imageSize: size)
        let inner = innerLips.pointsInImage(imageSize: size)
        guard let geometry = MouthLandmarkGeometry.measure(outerLips: outer, innerLips: inner),
              let first = outer.first else { return nil }
        let bounds = outer.dropFirst().reduce(CGRect(origin: first, size: .zero)) {
            CGRect(x: min($0.minX, $1.x), y: min($0.minY, $1.y),
                   width: max($0.maxX, $1.x) - min($0.minX, $1.x),
                   height: max($0.maxY, $1.y) - min($0.minY, $1.y))
        }
        let padding = bounds.width * 0.25
        let image = CIImage(cvPixelBuffer: packet.pixelBuffer)
        let crop = bounds.insetBy(dx: -padding, dy: -padding).integral.intersection(image.extent)
        guard !crop.isEmpty, crop.width >= 8, crop.height >= 8 else { return nil }
        let scale = min(1, 112 / max(crop.width, crop.height))
        let mouth = image.cropped(to: crop)
            .transformed(by: CGAffineTransform(translationX: -crop.minX, y: -crop.minY))
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        guard let jpeg = context.jpegRepresentation(of: mouth, colorSpace: CGColorSpaceCreateDeviceRGB()) else { return nil }
        return .init(timestampMs: packet.timestampMs, geometry: geometry, jpeg: jpeg)
    }
}

private final class CameraSilentSpeechFrames: @unchecked Sendable {
    struct Update: Sendable {
        let isMoving: Bool
        let inputInterrupted: Bool
        let sourceID: String
        let segment: [CameraSilentSpeechRequest.Frame]?
    }

    private let queue = DispatchQueue(label: "xdive.camera-silent-speech.frames", qos: .userInteractive)
    private let lock = NSLock()
    // Protected by lock.
    private var run: UUID?
    private var busy = false
    // Accessed only on queue.
    private var segmenter = LipActivitySegmenter()
    private var frames: [CameraSilentSpeechRequest.Frame] = []
    private var speaking = false
    private var lastRun: UUID?
    private var lastSource: String?
    private var lastTimestampMs: Double?
    private var lastArrival = 0.0
    private let analyze: (CameraFramePacket) throws -> CameraSilentSpeechRequest.Frame?

    init(analyze: @escaping (CameraFramePacket) throws -> CameraSilentSpeechRequest.Frame?) {
        self.analyze = analyze
    }

    func setRun(_ run: UUID?) {
        lock.lock()
        self.run = run
        if run == nil {
            queue.async { self.resetSegment() }
        }
        lock.unlock()
    }

    private func isCurrent(_ run: UUID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return self.run == run
    }

    private func finish() {
        lock.lock()
        busy = false
        lock.unlock()
    }

    func submit(
        _ packet: CameraFramePacket,
        forRun expectedRun: UUID? = nil,
        deliver: @escaping @MainActor @Sendable (UUID, Update) -> Void
    ) {
        guard !packet.deviceUID.isEmpty, packet.timestampMs.isFinite else { return }
        lock.lock()
        guard let run, expectedRun == nil || expectedRun == run, !busy else {
            lock.unlock()
            return
        }
        busy = true
        lock.unlock()

        let arrival = ProcessInfo.processInfo.systemUptime
        queue.async {
            guard self.isCurrent(run), let update = self.process(packet, run: run, arrival: arrival) else {
                self.finish()
                return
            }
            Task { @MainActor in
                defer { self.finish() }
                deliver(run, update)
            }
        }
    }

    private func process(_ packet: CameraFramePacket, run: UUID, arrival: Double) -> Update? {
        let gapMs = (arrival - lastArrival) * 1000
        if lastRun == run, lastSource != packet.deviceUID, gapMs < 750 { return nil }
        if lastRun != run || lastSource != packet.deviceUID || gapMs > LipActivitySegmenter.maximumFrameGapMs {
            resetSegment()
            lastTimestampMs = nil
        }
        if let timestamp = lastTimestampMs {
            guard packet.timestampMs > timestamp else { return nil }
            if packet.timestampMs - timestamp > LipActivitySegmenter.maximumFrameGapMs { resetSegment() }
        }
        lastRun = run
        lastSource = packet.deviceUID
        lastTimestampMs = packet.timestampMs
        lastArrival = arrival

        let frame: CameraSilentSpeechRequest.Frame
        do {
            guard let analyzed = try analyze(packet) else {
                resetSegment()
                return Update(isMoving: false, inputInterrupted: false, sourceID: packet.deviceUID, segment: nil)
            }
            frame = analyzed
        } catch {
            resetSegment()
            return Update(isMoving: false, inputInterrupted: true, sourceID: packet.deviceUID, segment: nil)
        }
        let activity = segmenter.ingest(frame.geometry, timestampMs: frame.timestampMs)
        if !speaking {
            frames.removeAll { frame.timestampMs - $0.timestampMs > 200 }
        }
        if frames.last.map({ frame.timestampMs - $0.timestampMs >= 25 }) ?? true {
            frames.append(frame)
        }
        if activity.speechStarted { speaking = true }

        var completed: [CameraSilentSpeechRequest.Frame]?
        if activity.speechEnded {
            completed = frames
            frames.removeAll(keepingCapacity: true)
            speaking = false
        }
        return Update(isMoving: activity.isMoving, inputInterrupted: false, sourceID: packet.deviceUID, segment: completed)
    }

    private func resetSegment() {
        segmenter = LipActivitySegmenter()
        frames.removeAll(keepingCapacity: true)
        speaking = false
    }
}

private final class CameraSilentSpeechSubscription: @unchecked Sendable {
    private let queue = DispatchQueue(label: "xdive.camera-silent-speech.subscription", qos: .userInitiated)
    private let bus: SharedCameraBus
    private var token: CameraSubscriptionToken?

    init(bus: SharedCameraBus) { self.bus = bus }

    func open(
        receive: @escaping @Sendable (CameraFramePacket) -> Void,
        failed: @escaping @Sendable () -> Void
    ) {
        queue.async {
            do {
                self.token = try self.bus.subscribe(
                    consumerId: "xdive.camera-silent-speech",
                    modalities: ["silent_speech_camera"],
                    handler: receive
                )
            } catch {
                failed()
            }
        }
    }

    func close() {
        queue.async {
            if let token = self.token { self.bus.unsubscribe(token) }
            self.token = nil
        }
    }
}

/// Uses the caller's shared camera bus and its camera-bus.json device policy. A bridge
/// initialized without a bus, or started in external-only mode, takes frames from the
/// caller's discovered visual source. All callers submit upright frames and monotonic ms.
@MainActor
public final class CameraSilentSpeechBridge: ObservableObject {
    public static let shared = CameraSilentSpeechBridge(cameraBus: VisionMultimodalTracker.shared.cameraBus)
    /// Local adapters are registered by config ID and should cooperate with task cancellation.
    public typealias LocalProvider = @Sendable (CameraSilentSpeechRequest) async throws -> [SilentSpeechHypothesis]

    @Published public private(set) var telemetryState: CapabilityTelemetryState
    @Published public private(set) var lastMatch: SilentSpeechMatch?
    public var onWordDetected: ((SilentSpeechMatch) -> Void)?
    /// Set by the caller from current screen context. Only these supplied terms enter provider requests.
    public var vocabularyHints: [String] = []

    private let worker: CameraSilentSpeechFrames
    private let subscription: CameraSilentSpeechSubscription?
    private let providers: [SilentSpeechProviderConfig.Provider]
    private let localProviders: [String: LocalProvider]
    private let threshold: Double
    private var run: UUID?
    private var watchdog: Task<Void, Never>?
    private var recognition: Task<Void, Never>?
    private var lastFrameAt = 0.0
    private var isMoving = false
    private var providerInterrupted = false
    private var inputInterrupted = false

    public convenience init(
        cameraBus: SharedCameraBus? = nil,
        config: SilentSpeechProviderConfig = .load(),
        localProviders: [String: LocalProvider] = [:]
    ) {
        let vision = CameraSilentSpeechVision()
        self.init(cameraBus: cameraBus, config: config, localProviders: localProviders, analyze: vision.frame)
    }

    init(
        cameraBus: SharedCameraBus?,
        config: SilentSpeechProviderConfig,
        localProviders: [String: LocalProvider],
        analyze: @escaping (CameraFramePacket) throws -> CameraSilentSpeechRequest.Frame?
    ) {
        subscription = cameraBus.map(CameraSilentSpeechSubscription.init(bus:))
        worker = CameraSilentSpeechFrames(analyze: analyze)
        providers = config.providers.filter { $0.kind == .http || localProviders[$0.id] != nil }
        self.localProviders = localProviders
        threshold = config.confidenceThreshold
        telemetryState = providers.isEmpty ? .unavailable : .available
    }

    deinit {
        subscription?.close()
        watchdog?.cancel()
        recognition?.cancel()
    }

    public func start(externalOnly: Bool = false) {
        guard run == nil, !providers.isEmpty else { return }
        let run = UUID()
        self.run = run
        isMoving = false
        providerInterrupted = false
        inputInterrupted = false
        lastMatch = nil
        lastFrameAt = ProcessInfo.processInfo.systemUptime
        worker.setRun(run)
        setTelemetry(.enabled)
        guard self.run == run else { return }
        if !externalOnly {
            subscription?.open { [weak self] packet in
                self?.enqueue(packet, forRun: run)
            } failed: { [weak self] in
                Task { @MainActor in
                    guard let self, self.run == run else { return }
                    self.checkForStalledInput(at: ProcessInfo.processInfo.systemUptime, allowance: 0)
                }
            }
        }
        watchdog = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled, let self, self.run == run else { return }
                self.checkForStalledInput(at: ProcessInfo.processInfo.systemUptime)
            }
        }
    }

    public func stop() {
        guard run != nil else { return }
        run = nil
        worker.setRun(nil)
        subscription?.close()
        watchdog?.cancel()
        watchdog = nil
        recognition?.cancel()
        recognition = nil
        setTelemetry(.available)
    }

    public nonisolated func ingestExternalFrame(_ pixelBuffer: CVPixelBuffer, timestampMs: Double, sourceID: String) {
        enqueue(CameraFramePacket(sequence: 0, timestampMs: timestampMs, deviceUID: sourceID, pixelBuffer: pixelBuffer))
    }

    private nonisolated func enqueue(_ packet: CameraFramePacket, forRun: UUID? = nil) {
        worker.submit(packet, forRun: forRun) { [weak self] run, update in
            self?.receive(update, run: run)
        }
    }

    private func receive(_ update: CameraSilentSpeechFrames.Update, run: UUID) {
        guard self.run == run else { return }
        lastFrameAt = ProcessInfo.processInfo.systemUptime
        isMoving = update.isMoving
        inputInterrupted = update.inputInterrupted
        guard recognition == nil else { return }
        guard let segment = update.segment, segment.count >= 3 else {
            refreshTelemetry()
            return
        }
        let request = CameraSilentSpeechRequest(
            sourceID: update.sourceID,
            frames: segment,
            vocabularyHints: Array(vocabularyHints.prefix(64).map { String($0.prefix(128)) })
        )
        recognition = Task { [weak self, providers, localProviders, threshold] in
            let results = await Self.recognize(request, providers: providers, localProviders: localProviders)
            guard !Task.isCancelled, let self, self.run == run else { return }
            let match = SilentSpeechNBestFusion.fuse(
                results, vocabularyHints: request.vocabularyHints, confidenceThreshold: threshold
            )
            self.providerInterrupted = results.isEmpty
            if let match {
                self.lastMatch = match
                if let action = self.onWordDetected, self.run == run {
                    self.setTelemetry(.acting)
                    if self.run == run { action(match) }
                }
            }
            guard self.run == run else { return }
            self.recognition = nil
            self.refreshTelemetry()
        }
        setTelemetry(.recognizing)
    }

    func checkForStalledInput(at now: Double, allowance: Double = 1.2) {
        guard run != nil, recognition == nil, now - lastFrameAt > allowance else { return }
        isMoving = false
        setTelemetry(.interrupted)
    }

    private func refreshTelemetry() {
        if inputInterrupted || ProcessInfo.processInfo.systemUptime - lastFrameAt > 1.2 {
            setTelemetry(.interrupted)
        } else if isMoving {
            setTelemetry(.tracking)
        } else {
            setTelemetry(providerInterrupted ? .interrupted : .enabled)
        }
    }

    private func setTelemetry(_ state: CapabilityTelemetryState) {
        if telemetryState != state { telemetryState = state }
    }

    private nonisolated static func recognize(
        _ request: CameraSilentSpeechRequest,
        providers: [SilentSpeechProviderConfig.Provider],
        localProviders: [String: LocalProvider]
    ) async -> [SilentSpeechNBestFusion.Result] {
        let body = providers.contains { $0.kind == .http } ? (try? JSONEncoder().encode(request)) : nil
        return await withTaskGroup(of: SilentSpeechNBestFusion.Result?.self) { group in
            for provider in providers {
                group.addTask {
                    do {
                        try Task.checkCancellation()
                        let hypotheses: [SilentSpeechHypothesis]
                        if provider.kind == .http {
                            guard let endpoint = provider.endpoint, let body else { return nil }
                            hypotheses = try await CameraSilentSpeechHTTP.shared.recognize(body, endpoint: endpoint)
                        } else if let local = localProviders[provider.id] {
                            hypotheses = try await local(request)
                        } else {
                            return nil
                        }
                        return .init(provider: provider, hypotheses: hypotheses)
                    } catch {
                        return nil
                    }
                }
            }
            var results: [SilentSpeechNBestFusion.Result] = []
            for await result in group {
                if let result { results.append(result) }
            }
            return results
        }
    }
}
