// Live AirPods Silent Speech Bridge using CoreMotion's CMHeadphoneMotionManager.
//
// Pattern adapted from `tools/read-silently-mouthed-words-from-headphone-motion/do-work/headphone-motion.swift`:
// - Checks `isDeviceMotionAvailable` & `authorizationStatus()` safely (zero crashes when AirPods aren't worn).
// - Captures 6-axis IMU frames (`rotationRate` rad/s + `userAcceleration` g) on a serial OperationQueue.
// - Pure, deterministic IMU feature extraction & cosine/DTW-normalized template matching for trained
//   silent-speech cues (e.g. `yes`, `stop`, `next`), persisting JSON templates to `~/.xdive/silent-speech-templates.json`.

import Combine
import CoreMotion
import Foundation

// MARK: - Data Types

public struct HeadphoneIMUSample: Codable, Equatable, Sendable {
    public let timestamp: Double
    public let rotationRate: [Double]      // [x, y, z] rad/s
    public let userAcceleration: [Double]  // [x, y, z] g

    public init(timestamp: Double, rotationRate: [Double], userAcceleration: [Double]) {
        self.timestamp = timestamp
        self.rotationRate = rotationRate
        self.userAcceleration = userAcceleration
    }
}

public struct SilentSpeechTemplate: Codable, Equatable, Identifiable, Sendable {
    public var id: String { word.lowercased() }
    public let word: String
    public let features: [Double]
    public let sampleCount: Int
    public let enrolledAtISO: String

    public init(
        word: String,
        features: [Double],
        sampleCount: Int,
        enrolledAtISO: String = ISO8601DateFormatter().string(from: Date())
    ) {
        self.word = word
        self.features = features
        self.sampleCount = sampleCount
        self.enrolledAtISO = enrolledAtISO
    }
}

public struct SilentSpeechMatch: Equatable, Sendable {
    public let word: String
    public let confidence: Double
    public let distance: Double

    public init(word: String, confidence: Double, distance: Double) {
        self.word = word
        self.confidence = confidence
        self.distance = distance
    }
}

public enum HeadphoneMotionStatus: Equatable, Sendable {
    case idle
    case unavailable
    case denied
    case restricted
    case notDetermined
    case waitingForAirPods
    case listening
    case enrolling(word: String)
    case error(String)

    public var displayText: String {
        switch self {
        case .idle: return "Off"
        case .unavailable: return "No compatible AirPods/headphone motion detected"
        case .denied: return "Motion access denied — allow xdive in System Settings"
        case .restricted: return "Motion access is restricted on this Mac"
        case .notDetermined: return "Waiting for Motion & Fitness permission"
        case .waitingForAirPods: return "Put AirPods in and select them as audio output"
        case .listening: return "Listening to AirPods head motion"
        case .enrolling(let word): return "Mouth \"\(word)\" silently…"
        case .error(let msg): return msg
        }
    }
}

// MARK: - Pure IMU Feature Extraction & Template Matching

public enum SilentSpeechMatcher {
    public static let minimumSamples = 4

    /// Fixed-length 6-axis motion signature (mean, RMS, peak-to-peak, and resampled energy envelope).
    /// Returns empty if there are too few samples.
    public static func extractFeatures(from samples: [HeadphoneIMUSample], envelopeBins: Int = 8) -> [Double] {
        guard samples.count >= minimumSamples else { return [] }
        let n = Double(samples.count)

        func channel(_ idx: Int, isRotation: Bool) -> [Double] {
            samples.map { s in
                let arr = isRotation ? s.rotationRate : s.userAcceleration
                return idx < arr.count ? arr[idx] : 0.0
            }
        }

        var vector: [Double] = []
        vector.reserveCapacity(18 + envelopeBins)

        // 6 channels × (rms, peak-to-peak, mean-abs) = 18 features
        for isRot in [true, false] {
            for axis in 0..<3 {
                let vals = channel(axis, isRotation: isRot)
                let mean = vals.reduce(0, +) / n
                let centered = vals.map { $0 - mean }
                let rms = (centered.reduce(0) { $0 + $1 * $1 } / n).squareRoot()
                let minV = centered.min() ?? 0
                let maxV = centered.max() ?? 0
                let p2p = maxV - minV
                let meanAbs = centered.reduce(0) { $0 + abs($1) } / n
                vector.append(rms)
                vector.append(p2p)
                vector.append(meanAbs)
            }
        }

        // Temporal normalized energy envelope (`envelopeBins` buckets) captures word cadence
        let mags: [Double] = samples.map { s in
            let rrSq = s.rotationRate.reduce(0) { $0 + $1 * $1 }
            let uaSq = s.userAcceleration.reduce(0) { $0 + $1 * $1 }
            return (rrSq + uaSq * 10.0).squareRoot()
        }
        let bins = max(4, envelopeBins)
        let maxMag = max(1e-6, mags.max() ?? 1e-6)
        for b in 0..<bins {
            let start = (b * mags.count) / bins
            let end = max(start + 1, ((b + 1) * mags.count) / bins)
            let slice = mags[start..<min(end, mags.count)]
            let avg = slice.reduce(0, +) / Double(max(1, slice.count))
            vector.append(avg / maxMag)
        }

        // L2-normalize for amplitude invariance across subtle/strong jaw motion
        let norm = vector.reduce(0) { $0 + $1 * $1 }.squareRoot()
        guard norm > 1e-8 else { return [] }
        return vector.map { $0 / norm }
    }

    public static func motionEnergyRMS(of samples: [HeadphoneIMUSample]) -> Double {
        guard !samples.isEmpty else { return 0 }
        let sumSq = samples.reduce(0.0) { acc, s in
            let rrSq = s.rotationRate.reduce(0) { $0 + $1 * $1 }
            let uaSq = s.userAcceleration.reduce(0) { $0 + $1 * $1 }
            return acc + rrSq + uaSq * 10.0
        }
        return (sumSq / Double(samples.count)).squareRoot()
    }

    public static func enrollTemplate(word: String, samples: [HeadphoneIMUSample]) -> SilentSpeechTemplate? {
        let trimmed = word.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let features = extractFeatures(from: samples)
        guard !features.isEmpty else { return nil }
        return SilentSpeechTemplate(word: trimmed, features: features, sampleCount: samples.count)
    }

    public static func cosineSimilarity(_ a: [Double], _ b: [Double]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return 0.0 }
        var dot = 0.0
        var na = 0.0
        var nb = 0.0
        for i in 0..<a.count {
            dot += a[i] * b[i]
            na += a[i] * a[i]
            nb += b[i] * b[i]
        }
        let denom = (na * nb).squareRoot()
        return denom > 1e-9 ? (dot / denom) : 0.0
    }

    public static func classify(
        samples: [HeadphoneIMUSample],
        templates: [SilentSpeechTemplate],
        threshold: Double = 0.85
    ) -> SilentSpeechMatch? {
        guard !templates.isEmpty else { return nil }
        let query = extractFeatures(from: samples)
        guard !query.isEmpty else { return nil }

        var best: SilentSpeechMatch?
        for template in templates {
            let sim = cosineSimilarity(query, template.features)
            let dist = max(0.0, 1.0 - sim)
            if sim >= threshold {
                if let current = best {
                    if sim > current.confidence {
                        best = SilentSpeechMatch(word: template.word, confidence: sim, distance: dist)
                    }
                } else {
                    best = SilentSpeechMatch(word: template.word, confidence: sim, distance: dist)
                }
            }
        }
        return best
    }
}

// MARK: - Live CoreMotion Headphone Silent Speech Bridge

@MainActor
public final class HeadphoneSilentSpeechBridge: ObservableObject {
    public static let shared = HeadphoneSilentSpeechBridge()

    @Published public private(set) var status: HeadphoneMotionStatus = .idle
    @Published public private(set) var isListening: Bool = false
    @Published public private(set) var sensorLocation: String = "unknown"
    @Published public private(set) var sampleRateHz: Double = 0.0
    @Published public private(set) var templates: [SilentSpeechTemplate] = []
    @Published public private(set) var lastMatch: SilentSpeechMatch?

    public var confidenceThreshold: Double = 0.85 {
        didSet {
            motionBox.lock.lock()
            motionBox.cachedConfidenceThreshold = confidenceThreshold
            motionBox.lock.unlock()
        }
    }
    public var motionOnsetRMSThreshold: Double = 0.04 {
        didSet {
            motionBox.lock.lock()
            motionBox.cachedOnsetRMSThreshold = motionOnsetRMSThreshold
            motionBox.lock.unlock()
        }
    }
    public var matchCooldownSeconds: Double = 0.9 {
        didSet {
            motionBox.lock.lock()
            motionBox.cachedMatchCooldownSeconds = matchCooldownSeconds
            motionBox.lock.unlock()
        }
    }
    public var onWordDetected: ((SilentSpeechMatch) -> Void)?

    private final class MotionStateBox: @unchecked Sendable {
        let lock = NSLock()
        var ringBuffer: [HeadphoneIMUSample] = []
        var enrollmentBuffer: [HeadphoneIMUSample] = []
        var enrollingWord: String?
        var firstTimestamp: Double?
        var lastTimestamp: Double = 0
        var totalSamples: Int = 0
        var lastMatchTime: Double = -.infinity
        var cachedTemplates: [SilentSpeechTemplate] = []
        var cachedConfidenceThreshold: Double = 0.85
        var cachedOnsetRMSThreshold: Double = 0.04
        var cachedMatchCooldownSeconds: Double = 0.9
    }

    private var manager: CMHeadphoneMotionManager?
    private let queue: OperationQueue = {
        let q = OperationQueue()
        q.name = "xdive.headphone-motion"
        q.maxConcurrentOperationCount = 1
        return q
    }()
    private let motionBox = MotionStateBox()
    private let templatesFileURL: URL

    public nonisolated static var defaultTemplatesFileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".xdive/silent-speech-templates.json")
    }

    public init(templatesFileURL: URL = HeadphoneSilentSpeechBridge.defaultTemplatesFileURL) {
        self.templatesFileURL = templatesFileURL
        loadTemplates()
    }

    private func ensuredManager() -> CMHeadphoneMotionManager? {
        guard Self.hasMotionUsageDescription() else { return nil }
        if let existing = manager { return existing }
        let created = CMHeadphoneMotionManager()
        manager = created
        return created
    }

    public var isHardwareAvailable: Bool {
        guard let mgr = ensuredManager() else { return false }
        return mgr.isDeviceMotionAvailable
    }

    public var shortcutStatus: String {
        switch status {
        case .denied, .restricted: return "Motion blocked"
        case .notDetermined: return "Allow motion"
        case .waitingForAirPods, .unavailable: return "Waiting for AirPods"
        case .error: return "Check connection"
        case .enrolling: return "Recording"
        case .listening: return templates.isEmpty ? "No shortcuts" : "Listening"
        case .idle:
            guard isHardwareAvailable else { return "No motion detected" }
            return templates.isEmpty ? "Set up" : "Off"
        }
    }

    public var canSaveShortcut: Bool {
        motionBox.lock.lock()
        defer { motionBox.lock.unlock() }
        return motionBox.enrollmentBuffer.count >= SilentSpeechMatcher.minimumSamples
    }

    public var authorizationState: String {
        guard Self.hasMotionUsageDescription() else { return "missing-usage-description" }
        switch CMHeadphoneMotionManager.authorizationStatus() {
        case .authorized: return "authorized"
        case .denied: return "denied"
        case .restricted: return "restricted"
        case .notDetermined: return "not-determined"
        @unknown default: return "unknown"
        }
    }

    public static func hasMotionUsageDescription(in bundle: Bundle = .main) -> Bool {
        guard let desc = bundle.object(forInfoDictionaryKey: "NSMotionUsageDescription") as? String else {
            return false
        }
        return !desc.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Starts live headphone IMU updates safely (never crashes when AirPods are absent,
    /// Motion access is denied, or the host process lacks `NSMotionUsageDescription` in Info.plist).
    public func start() {
        // macOS TCC terminates any process with SIGABRT if CoreMotion is initialized without NSMotionUsageDescription.
        guard let mgr = ensuredManager() else {
            status = .error("Motion usage description missing — launch the bundled xdive.app for live AirPods motion")
            isListening = false
            return
        }
        guard mgr.isDeviceMotionAvailable else {
            status = .unavailable
            isListening = false
            return
        }
        switch CMHeadphoneMotionManager.authorizationStatus() {
        case .denied:
            status = .denied
            isListening = false
            return
        case .restricted:
            status = .restricted
            isListening = false
            return
        case .notDetermined:
            status = .notDetermined
        case .authorized:
            status = .waitingForAirPods
        @unknown default:
            status = .waitingForAirPods
        }

        guard !isListening else { return }
        isListening = true
        motionBox.lock.lock()
        motionBox.ringBuffer.removeAll()
        motionBox.firstTimestamp = nil
        motionBox.totalSamples = 0
        motionBox.lock.unlock()

        mgr.startDeviceMotionUpdates(to: queue) { [weak self] motion, error in
            guard let self else { return }
            if let error {
                Task { @MainActor [weak self] in
                    self?.status = .error(error.localizedDescription)
                }
                return
            }
            guard let m = motion else { return }
            let sample = HeadphoneIMUSample(
                timestamp: m.timestamp,
                rotationRate: [m.rotationRate.x, m.rotationRate.y, m.rotationRate.z],
                userAcceleration: [m.userAcceleration.x, m.userAcceleration.y, m.userAcceleration.z]
            )
            let loc = Self.locationName(m.sensorLocation)
            self.ingestLiveSample(sample, location: loc)
        }
    }

    public func stop() {
        manager?.stopDeviceMotionUpdates()
        isListening = false
        motionBox.lock.lock()
        motionBox.enrollingWord = nil
        motionBox.enrollmentBuffer.removeAll()
        motionBox.lock.unlock()
        if case .unavailable = status { return }
        status = .idle
    }

    /// Begins capturing IMU samples for a single trained silent-speech word.
    public func beginEnrollment(word: String) {
        let trimmed = word.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if !isListening { start() }
        guard isListening, manager?.isDeviceMotionAvailable == true else { return }
        motionBox.lock.lock()
        motionBox.enrollingWord = trimmed
        motionBox.enrollmentBuffer.removeAll()
        motionBox.lock.unlock()
        status = .enrolling(word: trimmed)
    }

    @discardableResult
    public func finishEnrollment() -> SilentSpeechTemplate? {
        motionBox.lock.lock()
        let word = motionBox.enrollingWord
        let samples = motionBox.enrollmentBuffer
        motionBox.enrollingWord = nil
        motionBox.enrollmentBuffer.removeAll()
        motionBox.lock.unlock()

        if isListening {
            status = .listening
        }
        guard let word, let template = SilentSpeechMatcher.enrollTemplate(word: word, samples: samples) else {
            return nil
        }
        upsertTemplate(template)
        return template
    }

    public func upsertTemplate(_ template: SilentSpeechTemplate) {
        if let idx = templates.firstIndex(where: { $0.id == template.id }) {
            templates[idx] = template
        } else {
            templates.append(template)
        }
        syncTemplatesCache()
        saveTemplates()
    }

    public func removeTemplate(word: String) {
        let target = word.lowercased()
        templates.removeAll { $0.id == target }
        syncTemplatesCache()
        saveTemplates()
    }

    public func loadTemplates() {
        guard let data = try? Data(contentsOf: templatesFileURL),
              let decoded = try? JSONDecoder().decode([SilentSpeechTemplate].self, from: data) else {
            return
        }
        templates = decoded
        syncTemplatesCache()
    }

    private func syncTemplatesCache() {
        motionBox.lock.lock()
        motionBox.cachedTemplates = templates
        motionBox.lock.unlock()
    }

    public func saveTemplates() {
        let dir = templatesFileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(templates) {
            try? data.write(to: templatesFileURL, options: .atomic)
        }
    }

    private nonisolated func ingestLiveSample(_ sample: HeadphoneIMUSample, location: String) {
        var matched: SilentSpeechMatch?
        var hz = 0.0
        var shouldMarkListening = false
        var shouldPublish = false

        let box = motionBox
        box.lock.lock()
        let wasEmpty = (box.firstTimestamp == nil)
        if wasEmpty {
            box.firstTimestamp = sample.timestamp
            shouldMarkListening = true
        }
        box.lastTimestamp = sample.timestamp
        box.totalSamples += 1
        if let f = box.firstTimestamp, box.totalSamples > 1, box.lastTimestamp > f {
            hz = Double(box.totalSamples - 1) / (box.lastTimestamp - f)
        }

        if box.enrollingWord != nil {
            box.enrollmentBuffer.append(sample)
        } else {
            box.ringBuffer.append(sample)
            // Keep ~1.5s sliding window
            let cutoff = sample.timestamp - 1.5
            if let firstKeep = box.ringBuffer.firstIndex(where: { $0.timestamp >= cutoff }), firstKeep > 0 {
                box.ringBuffer.removeFirst(firstKeep)
            }
            if box.ringBuffer.count >= 16,
               (sample.timestamp - box.lastMatchTime) >= box.cachedMatchCooldownSeconds,
               SilentSpeechMatcher.motionEnergyRMS(of: box.ringBuffer) >= box.cachedOnsetRMSThreshold {
                let snapshot = box.ringBuffer
                let activeTemplates = box.cachedTemplates
                let threshold = box.cachedConfidenceThreshold
                if let hit = SilentSpeechMatcher.classify(samples: snapshot, templates: activeTemplates, threshold: threshold) {
                    matched = hit
                    box.lastMatchTime = sample.timestamp
                    box.ringBuffer.removeAll()
                }
            }
        }
        shouldPublish = shouldMarkListening || matched != nil || box.totalSamples % 15 == 0
        box.lock.unlock()

        if shouldPublish {
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.sensorLocation = location
                self.sampleRateHz = (hz * 10.0).rounded() / 10.0
                if shouldMarkListening, case .enrolling = self.status {
                    // Preserve enrolling status
                } else if shouldMarkListening {
                    self.status = .listening
                }
                if let matched {
                    self.lastMatch = matched
                    self.onWordDetected?(matched)
                }
            }
        }
    }

    private nonisolated static func locationName(_ location: CMDeviceMotion.SensorLocation) -> String {
        switch location {
        case .default: return "default"
        case .headphoneLeft: return "left"
        case .headphoneRight: return "right"
        @unknown default: return "unknown"
        }
    }
}
