import Foundation
#if os(iOS)
import UIKit
#endif
#if os(iOS) && canImport(LlamaVisionBridge)
import LlamaVisionBridge
#endif

public enum OnDeviceVisionError: Error, LocalizedError, Sendable {
    case runtimeUnavailable
    case modelFilesMissing(String)
    case screenshotMissing
    case inferenceFailed(String)
    case unparseableReply(String)

    public var errorDescription: String? {
        switch self {
        case .runtimeUnavailable:
            return "On-device vision runtime is only available on iOS."
        case .modelFilesMissing(let name):
            return "\(name) is not downloaded yet. Download it in Settings."
        case .screenshotMissing:
            return "Could not capture a screenshot for the on-device vision model."
        case .inferenceFailed(let reason):
            return "Local model error: \(reason)"
        case .unparseableReply(let snippet):
            return "Local model reply had no action: \(snippet)"
        }
    }
}

#if os(iOS) && canImport(LlamaVisionBridge)
/// Thread-safe actor owning one loaded `lv_engine` so Metal buffers stay warm across steps
/// and are cleanly released if the user switches models or stops the session.
actor LlamaVisionRuntimeActor {
    static let shared = LlamaVisionRuntimeActor()

    private var loadedModelPath: String?
    private var loadedMMProjPath: String?
    private var engine: OpaquePointer?

    func unload() {
        if let engine {
            lv_engine_free(engine)
            self.engine = nil
        }
        loadedModelPath = nil
        loadedMMProjPath = nil
    }

    func infer(
        modelPath: String,
        mmprojPath: String,
        systemPrompt: String,
        userPrompt: String,
        imageData: Data,
        maxTokens: Int32 = 220
    ) throws -> String {
        if loadedModelPath != modelPath || loadedMMProjPath != mmprojPath || engine == nil {
            unload()
            var errBuf = [CChar](repeating: 0, count: 512)
            let loaded = lv_engine_load(
                modelPath,
                mmprojPath,
                2048,
                99,
                4,
                &errBuf,
                errBuf.count
            )
            guard let loaded else {
                let message = String(cString: errBuf)
                throw OnDeviceVisionError.inferenceFailed(message)
            }
            engine = loaded
            loadedModelPath = modelPath
            loadedMMProjPath = mmprojPath
        }

        guard let engine else {
            throw OnDeviceVisionError.inferenceFailed("Vision engine failed to initialize.")
        }

        var outBuf = [CChar](repeating: 0, count: 8192)
        var errBuf = [CChar](repeating: 0, count: 512)
        let rc: Int32 = imageData.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return -2 }
            return lv_engine_infer_vision(
                engine,
                systemPrompt,
                userPrompt,
                base,
                imageData.count,
                maxTokens,
                &outBuf,
                outBuf.count,
                &errBuf,
                errBuf.count
            )
        }
        guard rc == 0 else {
            let message = String(cString: errBuf)
            throw OnDeviceVisionError.inferenceFailed(message)
        }
        return String(cString: outBuf)
    }
}
#endif

/// `ActionModel` backed by a 100% on-device GGUF vision-language model (`LFM3-VL-2B-MobileAgent`,
/// `LFM2.5-VL-450M-MobileAgent`, `MAI-UI-2B`, etc.) running locally via Metal with ZERO API key.
public struct OnDeviceVisionActionModel: ActionModel {
    public let name: String
    public let modelURL: URL
    public let mmprojURL: URL
    public let maxImageDimension: CGFloat

    public init(
        name: String,
        modelURL: URL,
        mmprojURL: URL,
        maxImageDimension: CGFloat = 672
    ) {
        self.name = name
        self.modelURL = modelURL
        self.mmprojURL = mmprojURL
        self.maxImageDimension = maxImageDimension
    }

    public func actions(for request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error> {
        let modelURL = modelURL
        let mmprojURL = mmprojURL
        let name = name
        let maxDim = maxImageDimension

        return AsyncThrowingStream { continuation in
            let task = Task {
                let start = ContinuousClock.now
                func finish(with actions: [Action]) throws {
                    try Task.checkCancellation()
                    let duration = start.duration(to: .now).components
                    let milliseconds = Double(duration.seconds) * 1_000 + Double(duration.attoseconds) / 1e15
                    for action in actions { continuation.yield(.action(action)) }
                    continuation.yield(.finished(.init(firstTokenMs: milliseconds, firstActionMs: milliseconds, totalMs: milliseconds)))
                    continuation.finish()
                }
                do {
                    if let decisions = OnDeviceSpeechDecision.actions(for: request) {
                        try finish(with: decisions)
                        return
                    }
                    #if os(iOS) && canImport(LlamaVisionBridge)
                    let fm = FileManager.default
                    guard fm.fileExists(atPath: modelURL.path), fm.fileExists(atPath: mmprojURL.path) else {
                        throw OnDeviceVisionError.modelFilesMissing(name)
                    }
                    guard let rawJPEG = request.observation.jpeg, !rawJPEG.isEmpty else {
                        throw OnDeviceVisionError.screenshotMissing
                    }

                    let compactJPEG = Self.downscaleJPEGIfNeeded(rawJPEG, maxDimension: maxDim)
                    let userPrompt = MobileAgentActionParser.userPrompt(for: request)
                    let reply = try await LlamaVisionRuntimeActor.shared.infer(
                        modelPath: modelURL.path,
                        mmprojPath: mmprojURL.path,
                        systemPrompt: MobileAgentActionParser.systemPrompt,
                        userPrompt: userPrompt,
                        imageData: compactJPEG
                    )
                    try Task.checkCancellation()

                    let actions = MobileAgentActionParser.parseActions(
                        from: reply,
                        screenWidth: request.observation.width,
                        screenHeight: request.observation.height
                    )
                    guard !actions.isEmpty else {
                        let snippet = String(reply.trimmingCharacters(in: .whitespacesAndNewlines).prefix(120))
                        throw OnDeviceVisionError.unparseableReply(snippet.isEmpty ? "(empty)" : snippet)
                    }

                    try finish(with: actions)
                    #else
                    throw OnDeviceVisionError.runtimeUnavailable
                    #endif
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    public static func unloadCachedEngine() {
        #if os(iOS) && canImport(LlamaVisionBridge)
        Task { await LlamaVisionRuntimeActor.shared.unload() }
        #endif
    }

    #if os(iOS)
    private static func downscaleJPEGIfNeeded(_ data: Data, maxDimension: CGFloat) -> Data {
        guard let image = UIImage(data: data) else { return data }
        let size = image.size
        let longest = max(size.width, size.height)
        guard longest > maxDimension, longest > 0 else { return data }
        let scale = maxDimension / longest
        let targetSize = CGSize(width: (size.width * scale).rounded(), height: (size.height * scale).rounded())
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        let renderer = UIGraphicsImageRenderer(size: targetSize, format: format)
        let resized = renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: targetSize))
        }
        return resized.jpegData(compressionQuality: 0.78) ?? data
    }
    #endif
}
