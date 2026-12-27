import AVFoundation

/// A moment that is one video and nothing else is not filmed: the part of the file is saved as it is, at its own size and
/// sharpness, with nothing drawn behind it.
public extension MomentFilm {
    /// `from`, `to`: milliseconds, as the row's `cut` has them. Nil: its start, its end. An older file of the name stays.
    static func savePart(
        of file: URL, from: Double?, to: Double?, name: String, in folder: URL, progress: @escaping (Double) -> Void = { _ in }
    ) async throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let asset = AVURLAsset(url: file)
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else {
            throw MomentFilmError("This video can’t be saved.")
        }
        let saved = place(for: name, type: "mp4", in: folder)
        let start = CMTime(value: Int64((from ?? 0).rounded()), timescale: 1000)
        let end = to.map { CMTime(value: Int64($0.rounded()), timescale: 1000) } ?? .positiveInfinity
        session.outputURL = saved
        session.outputFileType = .mp4
        session.timeRange = CMTimeRange(start: start, end: end)
        let watching = Task { @MainActor in
            while !Task.isCancelled {
                progress(Double(session.progress))
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }
        defer { watching.cancel() }
        await withTaskCancellationHandler { await session.export() } onCancel: { session.cancelExport() }
        guard session.status == .completed else {
            try? FileManager.default.removeItem(at: saved)
            try Task.checkCancellation()
            throw MomentFilmError(session.error?.localizedDescription ?? "This video can’t be saved.")
        }
        return saved
    }
}
