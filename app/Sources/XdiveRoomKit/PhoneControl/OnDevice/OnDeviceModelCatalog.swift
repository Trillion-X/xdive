import Combine
import CryptoKit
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
    public var modelBytes: Int64?
    public var modelSHA256: String?
    public var mmprojBytes: Int64?
    public var mmprojSHA256: String?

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

    private final class BundleAnchor {}

    private static var roomKitBundle: Bundle {
        let folders = [
            Bundle.main.resourceURL,
            Bundle.main.bundleURL,
            Bundle(for: BundleAnchor.self).bundleURL.deletingLastPathComponent(),
        ]
        return folders.lazy
            .compactMap { $0.flatMap { Bundle(url: $0.appendingPathComponent("xdive_XdiveRoomKit.bundle")) } }
            .first ?? Bundle(for: BundleAnchor.self)
    }

    public static let bundledShelf = (roomKitBundle.url(forResource: "shelf", withExtension: "json")
        ?? roomKitBundle.url(forResource: "shelf", withExtension: "json", subdirectory: "Resources"))
        .flatMap { try? Data(contentsOf: $0) }

    public static func loadShelf(_ data: Data) throws -> [Self] {
        struct Catalog: Decodable {
            let on_device_vision: [OnDeviceModelDescriptor]
        }
        return try JSONDecoder().decode(Catalog.self, from: data).on_device_vision.filter { model in
            let names = [model.id, model.modelFileName, model.mmprojFileName]
            let urls = [model.modelURL, model.mmprojURL]
            return names.allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("/") && !$0.contains("\\") }
                && urls.allSatisfy { URL(string: $0)?.scheme == "https" }
                && [model.modelBytes, model.mmprojBytes].allSatisfy { ($0 ?? 0) > 0 }
                && [model.modelSHA256, model.mmprojSHA256].allSatisfy {
                    $0?.utf8.count == 64 && $0?.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } == true
                }
        }
    }

    public static let starterCatalog = bundledShelf.flatMap { try? loadShelf($0) } ?? []
    public static let defaultModel = starterCatalog.first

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
            self.selectedModelID = catalog.first?.id ?? ""
        }
        refreshInstalledState()
    }

    public var selectedModel: OnDeviceModelDescriptor? {
        catalog.first(where: { $0.id == selectedModelID })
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
            if hasFile(files.model, bytes: item.modelBytes, fm: fm) && hasFile(files.mmproj, bytes: item.mmprojBytes, fm: fm) {
                found.insert(item.id)
            }
        }
        downloadedModelIDs = found
    }

    public func download(_ descriptor: OnDeviceModelDescriptor) {
        guard catalog.contains(descriptor) else { return }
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
                if !self.hasFile(files.mmproj, bytes: descriptor.mmprojBytes, fm: FileManager.default) {
                    self.downloadStatusText = "Downloading vision encoder (\(descriptor.displayName))…"
                    guard let mmURL = URL(string: descriptor.mmprojURL) else {
                        throw URLError(.badURL)
                    }
                    try await Self.downloadFile(from: mmURL, to: files.mmproj, bytes: descriptor.mmprojBytes, sha256: descriptor.mmprojSHA256) { frac in
                        Task { @MainActor [weak self] in
                            self?.downloadProgress = frac * 0.18
                        }
                    }
                }
                try Task.checkCancellation()

                if !self.hasFile(files.model, bytes: descriptor.modelBytes, fm: FileManager.default) {
                    self.downloadStatusText = "Downloading model weights (\(descriptor.approxSizeLabel))…"
                    guard let modelURL = URL(string: descriptor.modelURL) else {
                        throw URLError(.badURL)
                    }
                    try await Self.downloadFile(from: modelURL, to: files.model, bytes: descriptor.modelBytes, sha256: descriptor.modelSHA256) { frac in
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
        guard catalog.contains(descriptor) else { return }
        if downloadingModelID == descriptor.id {
            cancelDownload()
        }
        let dir = baseDirectory.appendingPathComponent(descriptor.id, isDirectory: true)
        try? FileManager.default.removeItem(at: dir)
        refreshInstalledState()
        downloadStatusText = "Removed \(descriptor.displayName)."
    }

    private func hasFile(_ url: URL, bytes: Int64?, fm: FileManager) -> Bool {
        guard let attrs = try? fm.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? NSNumber else {
            return false
        }
        return bytes.map { $0 == size.int64Value } ?? (size.int64Value > 1024 * 1024)
    }

    private static func downloadFile(
        from remoteURL: URL,
        to destinationURL: URL,
        bytes: Int64?,
        sha256: String?,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        final class Delegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
            let destinationURL: URL
            let bytes: Int64?
            let sha256: String?
            let onProgress: @Sendable (Double) -> Void
            var continuation: CheckedContinuation<Void, Error>?
            var finished = false

            init(destinationURL: URL, bytes: Int64?, sha256: String?, onProgress: @escaping @Sendable (Double) -> Void) {
                self.destinationURL = destinationURL
                self.bytes = bytes
                self.sha256 = sha256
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
                    if let bytes, let sha256 {
                        let file = try FileHandle(forReadingFrom: location)
                        defer { try? file.close() }
                        // outside protocol: Hugging Face LFS SHA-256 artifact digests.
                        var sum = SHA256()
                        var count: Int64 = 0
                        while let chunk = try file.read(upToCount: 1024 * 1024), !chunk.isEmpty {
                            count += Int64(chunk.count)
                            guard count <= bytes else { throw URLError(.cannotDecodeContentData) }
                            sum.update(data: chunk)
                        }
                        guard count == bytes, sum.finalize().map({ String(format: "%02x", $0) }).joined() == sha256 else {
                            throw URLError(.cannotDecodeContentData)
                        }
                    }
                    let fm = FileManager.default
                    let tempTarget = destinationURL.appendingPathExtension("part")
                    try? fm.removeItem(at: tempTarget)
                    try fm.moveItem(at: location, to: tempTarget)
                    if fm.fileExists(atPath: destinationURL.path) {
                        _ = try fm.replaceItemAt(destinationURL, withItemAt: tempTarget)
                    } else {
                        try fm.moveItem(at: tempTarget, to: destinationURL)
                    }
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

        let delegate = Delegate(destinationURL: destinationURL, bytes: bytes, sha256: sha256, onProgress: onProgress)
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
