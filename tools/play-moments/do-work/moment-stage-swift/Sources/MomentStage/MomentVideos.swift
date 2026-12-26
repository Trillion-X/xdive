import Foundation

public extension MomentFilm {
    /// A moment as a video in Movies, in the app's own folder, under the moment's name. An older one of that name stays.
    func save(_ row: [String: Any], inMoviesOf app: String, width: Int, height: Int, ground: Ground,
              progress: @escaping (Double) -> Void = { _ in }) async throws -> URL {
        let folder = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask)[0].appendingPathComponent(app)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = Self.place(for: row["name"] as? String ?? "", type: ground == .clear ? "mov" : "mp4", in: folder)
        try await save(row, as: .video(width: width, height: height, fps: 30), ground: ground, to: file, progress: progress)
        return file
    }

    /// A name that is free. What a file can't be called with becomes a space, and a dot in front would hide the file.
    nonisolated internal static func place(for name: String, type: String, in folder: URL) -> URL {
        let plain = name.components(separatedBy: CharacterSet(charactersIn: "/:").union(.newlines).union(.controlCharacters)).joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: ".").union(.whitespaces))
        let short = plain.isEmpty ? "Moment" : String(plain.prefix(80))
        var file = folder.appendingPathComponent("\(short).\(type)"), number = 2
        while FileManager.default.fileExists(atPath: file.path) {
            file = folder.appendingPathComponent("\(short) \(number).\(type)")
            number += 1
        }
        return file
    }
}
