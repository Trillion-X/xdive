import Foundation
import MomentMaker
import MomentStage

// “Clip that”, as the app has it: the service made a clip, or says why not; and the maker asks for the file behind a
// video or a sound, for the strip that picks a part of it.

extension Moments {
    func hearClip(_ type: String, _ message: [String: Any]) {
        guard type == "moment:clipped" else {
            guard let words = message["words"] as? String else { return }
            let link = (message["open"] as? [String: Any])
            app.failed(words, link?["address"] as? String, link?["words"] as? String)
            return
        }
        guard let id = message["id"] as? String else { return }
        // So its picture and its file are known before the card asks for them.
        if let data = message["data"] as? [String: [String: Any]] { learn(data) }
        // One an AI made takes nobody's screen: it waits in the list behind the bell.
        if message["by_ai"] as? Bool == true {
            app.list((message["row"] as? [String: Any])?["name"] as? String ?? "Clip", "A clip is ready.", id)
        } else {
            app.openMenu()
            open(id)
        }
    }

    /// The one place that decides how a moment is saved: one video and nothing else is that video's part, in Movies, as it is.
    /// Nil: it is filmed like any other moment.
    func saveItsVideo(_ row: MomentValue, progress: @escaping (Double) -> Void) async throws -> URL? {
        guard row.isItsVideo, let video = row.oneVideo, let part = part(video) else { return nil }
        let cut = row["do"].list[0]["with"]["cut"].list
        return try await MomentFilm.savePart(
            of: part.file, from: cut.first?.number, to: cut.count > 1 ? cut[1].number : nil, name: row["name"].words ?? "Clip",
            in: app.movies, progress: progress)
    }

    /// The file behind `video:name` or `sound:name`: theirs, or one the player ships with.
    func part(_ word: String) -> MomentPart? {
        let pair = word.split(separator: ":", maxSplits: 1).map(String.init)
        guard pair.count == 2 else { return nil }
        let table = pair[0] + "s"
        let row = own[table]?[pair[1]] as? [String: Any] ?? (Self.rows[table] as? [String: Any])?[pair[1]] as? [String: Any]
        guard let file = row?["file"] as? String ?? ((row?["takes"] as? [[String: Any]])?.first?["file"] as? String) else { return nil }
        let url: URL? = file.hasPrefix("own/") ? Self.ownFiles.appendingPathComponent(String(file.dropFirst(4)))
            : Self.player?.appendingPathComponent(file.contains("/") ? file : "pieces/\(table)/\(file)")
        guard let url, FileManager.default.fileExists(atPath: url.path) else { return nil }
        return MomentPart(file: url, loud: Float(min(1, max(0, app.level()))))
    }
}
