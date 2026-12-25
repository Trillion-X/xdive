import Combine
import Foundation

/// Open-DATA descriptor for an on-device multimodal GGUF + vision projector (`mmproj`) model
/// that runs 100% locally on the iPhone via Metal with zero API key and zero cloud dependency.
public struct OnDeviceModelDescriptor: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var displayName: String
    public var subtitle: String
    public var approxSizeLabel: String
    public var modelFileName: String
    public var modelURL: String
    public var mmprojFileName: String
    public var mmprojURL: String

    public init(
        id: String,
        displayName: String,
        subtitle: String,
        approxSizeLabel: String,
        modelFileName: String,
        modelURL: String,
        mmprojFileName: String,
        mmprojURL: String
    ) {
        self.id = id
        self.displayName = displayName
        self.subtitle = subtitle
        self.approxSizeLabel = approxSizeLabel
        self.modelFileName = modelFileName
        self.modelURL = modelURL
        self.mmprojFileName = mmprojFileName
        self.mmprojURL = mmprojURL
    }

    /// The models a person can choose from: open files on Hugging Face, for any llama.cpp.
    /// What each says of itself was measured by the maker of the first two, on one and the same test (AndroidWorld, seed 30):
    /// https://github.com/experimentalmachines/lfm3-mobile-agent/blob/main/docs/results.md. Read there on Dec 25, 2026.
    public static let starterCatalog: [OnDeviceModelDescriptor] = [
        OnDeviceModelDescriptor(
            id: "lfm3-vl-2b-mobile",
            displayName: "LFM3-VL 2B",
            subtitle: "The quick one. It did 18 of 116 tasks in a test on Android.",
            approxSizeLabel: "1.30 GB",
            modelFileName: "LFM3-VL-2B-MobileAgent-Q4_K_M.gguf",
            modelURL: "https://huggingface.co/experimentalmachines/LFM3-VL-2B-MobileAgent-GGUF/resolve/main/LFM3-VL-2B-MobileAgent-Q4_K_M.gguf",
            mmprojFileName: "mmproj-LFM3-VL-2B-Q8_0.gguf",
            mmprojURL: "https://huggingface.co/experimentalmachines/LFM3-VL-2B-MobileAgent-GGUF/resolve/main/mmproj-LFM3-VL-2B-Q8_0.gguf"
        ),
        OnDeviceModelDescriptor(
            id: "lfm25-vl-450m-mobile",
            displayName: "LFM2.5-VL 450M",
            subtitle: "The smallest, to try it out. It did 2 of the 116.",
            approxSizeLabel: "332 MB",
            modelFileName: "LFM2.5-VL-450M-MobileAgent-Dev-AndroidControlOnly-Q4_K_M.gguf",
            modelURL: "https://huggingface.co/experimentalmachines/LFM2.5-VL-450M-MobileAgent-Dev-AndroidControlOnly-GGUF/resolve/main/LFM2.5-VL-450M-MobileAgent-Dev-AndroidControlOnly-Q4_K_M.gguf",
            mmprojFileName: "mmproj-LFM2.5-VL-450m-Q8_0.gguf",
            mmprojURL: "https://huggingface.co/experimentalmachines/LFM2.5-VL-450M-MobileAgent-Dev-AndroidControlOnly-GGUF/resolve/main/mmproj-LFM2.5-VL-450m-Q8_0.gguf"
        ),
        OnDeviceModelDescriptor(
            id: "mai-ui-2b",
            displayName: "MAI-UI 2B",
            subtitle: "The most able. It did 32 of the 116, and takes three times as long.",
            // At 4 bits its answers fall apart, so it's the 8-bit file.
            approxSizeLabel: "2.28 GB",
            modelFileName: "MAI-UI-2B.Q8_0.gguf",
            modelURL: "https://huggingface.co/mradermacher/MAI-UI-2B-GGUF/resolve/main/MAI-UI-2B.Q8_0.gguf",
            mmprojFileName: "MAI-UI-2B.mmproj-Q8_0.gguf",
            mmprojURL: "https://huggingface.co/mradermacher/MAI-UI-2B-GGUF/resolve/main/MAI-UI-2B.mmproj-Q8_0.gguf"
        ),
    ]

    public static let defaultModel = starterCatalog[0]
}

/// Manages downloading, verifying, selecting, and removing on-device GGUF vision models.
@MainActor
public final class OnDeviceModelStore: ObservableObject {
    private static let selectedIDKey = "ai.xdive.phone-control.on-device-model-id.v1"

    @Published public private(set) var catalog: [OnDeviceModelDescriptor]
    @Published public private(set) var selectedModelID: String
    @Published public private(set) var downloadingModelID: String?
    @Published public private(set) var downloadProgress: Double = 0
    @Published public private(set) var downloadStatusText: String?
    @Published public private(set) var downloadErrorText: String?
    @Published public private(set) var downloadedModelIDs: Set<String> = []

    private let baseDirectory: URL
    private let userDefaults: UserDefaults
    private var activeTask: Task<Void, Never>?

    public init(
        catalog: [OnDeviceModelDescriptor] = OnDeviceModelDescriptor.starterCatalog,
        baseDirectory: URL? = nil,
        userDefaults: UserDefaults = .standard
    ) {
        self.catalog = catalog
        self.userDefaults = userDefaults
        if let baseDirectory {
            self.baseDirectory = baseDirectory
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.baseDirectory = appSupport.appendingPathComponent("xdive-models", isDirectory: true)
        }
        let saved = userDefaults.string(forKey: Self.selectedIDKey)
        if let saved, catalog.contains(where: { $0.id == saved }) {
            self.selectedModelID = saved
        } else {
            self.selectedModelID = catalog.first?.id ?? OnDeviceModelDescriptor.defaultModel.id
        }
        refreshInstalledState()
    }

    public var selectedModel: OnDeviceModelDescriptor {
        catalog.first(where: { $0.id == selectedModelID }) ?? OnDeviceModelDescriptor.defaultModel
    }

    public var isSelectedModelDownloaded: Bool {
        downloadedModelIDs.contains(selectedModelID)
    }

    public func isDownloaded(_ id: String) -> Bool {
        downloadedModelIDs.contains(id)
    }

    public func paths(for descriptor: OnDeviceModelDescriptor) -> (model: URL, mmproj: URL) {
        let dir = baseDirectory.appendingPathComponent(descriptor.id, isDirectory: true)
        return (
            model: dir.appendingPathComponent(descriptor.modelFileName),
            mmproj: dir.appendingPathComponent(descriptor.mmprojFileName)
        )
    }

    public func selectModel(_ id: String) {
        guard catalog.contains(where: { $0.id == id }) else { return }
        selectedModelID = id
        userDefaults.set(id, forKey: Self.selectedIDKey)
        refreshInstalledState()
    }

    public func refreshInstalledState() {
        var found: Set<String> = []
        let fm = FileManager.default
        for item in catalog {
            let files = paths(for: item)
            if isNonEmptyFile(files.model, fm: fm) && isNonEmptyFile(files.mmproj, fm: fm) {
                found.insert(item.id)
            }
        }
        downloadedModelIDs = found
    }

    public func download(_ descriptor: OnDeviceModelDescriptor) {
        cancelDownload()
        selectModel(descriptor.id)
        downloadingModelID = descriptor.id
        downloadProgress = 0
        downloadErrorText = nil
        downloadStatusText = "Starting \(descriptor.displayName)…"

        let files = paths(for: descriptor)
        let dir = files.model.deletingLastPathComponent()

        activeTask = Task { [weak self] in
            guard let self else { return }
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                // Download smaller vision projector first (0% -> 18%), then main GGUF (18% -> 100%).
                if !self.isNonEmptyFile(files.mmproj, fm: FileManager.default) {
                    self.downloadStatusText = "Downloading vision encoder (\(descriptor.displayName))…"
                    guard let mmURL = URL(string: descriptor.mmprojURL) else {
                        throw URLError(.badURL)
                    }
                    try await Self.downloadFile(from: mmURL, to: files.mmproj) { frac in
                        Task { @MainActor [weak self] in
                            self?.downloadProgress = frac * 0.18
                        }
                    }
                }
                try Task.checkCancellation()

                if !self.isNonEmptyFile(files.model, fm: FileManager.default) {
                    self.downloadStatusText = "Downloading model weights (\(descriptor.approxSizeLabel))…"
                    guard let modelURL = URL(string: descriptor.modelURL) else {
                        throw URLError(.badURL)
                    }
                    try await Self.downloadFile(from: modelURL, to: files.model) { frac in
                        Task { @MainActor [weak self] in
                            self?.downloadProgress = 0.18 + frac * 0.82
                        }
                    }
                }

                // A file an older list had here is of no use any more, and a large one.
                for old in (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
                where ![files.model, files.mmproj].map(\.lastPathComponent).contains(old.lastPathComponent) { try? FileManager.default.removeItem(at: old) }
                self.refreshInstalledState()
                self.downloadingModelID = nil
                self.downloadProgress = 1.0
                self.downloadStatusText = "\(descriptor.displayName) ready on device."
                self.downloadErrorText = nil
            } catch is CancellationError {
                self.downloadingModelID = nil
                self.downloadProgress = 0
                self.downloadStatusText = "Download cancelled."
            } catch {
                self.downloadingModelID = nil
                self.downloadProgress = 0
                self.downloadStatusText = nil
                self.downloadErrorText = "Download failed: \(error.localizedDescription)"
            }
        }
    }

    public func cancelDownload() {
        activeTask?.cancel()
        activeTask = nil
        downloadingModelID = nil
        downloadProgress = 0
    }

    public func deleteModel(_ descriptor: OnDeviceModelDescriptor) {
        if downloadingModelID == descriptor.id {
            cancelDownload()
        }
        let dir = baseDirectory.appendingPathComponent(descriptor.id, isDirectory: true)
        try? FileManager.default.removeItem(at: dir)
        refreshInstalledState()
        downloadStatusText = "Removed \(descriptor.displayName)."
    }

    private func isNonEmptyFile(_ url: URL, fm: FileManager) -> Bool {
        guard let attrs = try? fm.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? NSNumber else {
            return false
        }
        return size.int64Value > 1024 * 1024
    }

    private static func downloadFile(
        from remoteURL: URL,
        to destinationURL: URL,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        final class Delegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
            let destinationURL: URL
            let onProgress: @Sendable (Double) -> Void
            var continuation: CheckedContinuation<Void, Error>?
            var finished = false

            init(destinationURL: URL, onProgress: @escaping @Sendable (Double) -> Void) {
                self.destinationURL = destinationURL
                self.onProgress = onProgress
            }

            func urlSession(
                _ session: URLSession,
                downloadTask: URLSessionDownloadTask,
                didWriteData bytesWritten: Int64,
                totalBytesWritten: Int64,
                totalBytesExpectedToWrite: Int64
            ) {
                guard totalBytesExpectedToWrite > 0 else { return }
                let fraction = min(1.0, max(0.0, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)))
                onProgress(fraction)
            }

            func urlSession(
                _ session: URLSession,
                downloadTask: URLSessionDownloadTask,
                didFinishDownloadingTo location: URL
            ) {
                do {
                    if let http = downloadTask.response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                        throw NSError(
                            domain: "OnDeviceModelStore",
                            code: http.statusCode,
                            userInfo: [NSLocalizedDescriptionKey: "Server returned HTTP \(http.statusCode)"]
                        )
                    }
                    let fm = FileManager.default
                    let tempTarget = destinationURL.appendingPathExtension("part")
                    try? fm.removeItem(at: tempTarget)
                    try fm.moveItem(at: location, to: tempTarget)
                    try? fm.removeItem(at: destinationURL)
                    try fm.moveItem(at: tempTarget, to: destinationURL)
                    finish(with: .success(()))
                } catch {
                    finish(with: .failure(error))
                }
            }

            func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
                if let error {
                    finish(with: .failure(error))
                }
            }

            private func finish(with result: Result<Void, Error>) {
                guard !finished else { return }
                finished = true
                continuation?.resume(with: result)
                continuation = nil
            }
        }

        let delegate = Delegate(destinationURL: destinationURL, onProgress: onProgress)
        let config = URLSessionConfiguration.default
        config.waitsForConnectivity = true
        config.timeoutIntervalForResource = 3600
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        let downloadTask = session.downloadTask(with: remoteURL)

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                delegate.continuation = continuation
                downloadTask.resume()
            }
        } onCancel: {
            downloadTask.cancel()
        }
        session.finishTasksAndInvalidate()
    }
}
