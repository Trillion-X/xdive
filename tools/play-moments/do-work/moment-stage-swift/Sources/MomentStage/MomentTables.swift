// What the player's folder holds for an app that shows a picture or plays a sound itself: the stills that were drawn when the
// tool was built, the pictures, and the first take of a sound. No page is needed for it, and nothing is read before it is asked for.
import AppKit

@MainActor public final class MomentTables {
    private let files: OwnFiles
    private let brought: OwnFiles?
    private let images = NSCache<NSString, NSImage>()
    // The web view and native pickers share one read of the same immutable file.
    private final class Catalog: @unchecked Sendable {
        let ready = DispatchGroup()
        var bytes: Data?
        var rows: [String: Any] = [:]

        init(_ file: URL) {
            ready.enter()
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                defer { ready.leave() }
                guard let data = try? Data(contentsOf: file, options: .mappedIfSafe) else { return }
                bytes = data
                rows = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
            }
        }
    }

    private static var catalogs: [URL: Catalog] = [:]

    private static func catalog(_ file: URL) -> Catalog {
        if let found = catalogs[file] { return found }
        let made = Catalog(file)
        catalogs[file] = made
        return made
    }

    public func prepare() {
        if let file = files.inside("built-stored-bytes/data.json") { _ = Self.catalog(file) }
    }

    static func bytes(_ file: URL) -> Data? {
        let found = catalog(file)
        found.ready.wait()
        return found.bytes
    }

    public static func shipped(in folder: URL) -> [String: Any] {
        let file = folder.appendingPathComponent("built-stored-bytes/data.json").resolvingSymlinksInPath().standardizedFileURL
        let found = catalog(file)
        found.ready.wait()
        return found.rows
    }

    /// Of the joined rows only what is asked for here.
    private lazy var rows: [String: [String: Any]] = {
        let all = files.shipped
        return ["moments", "pictures", "sounds", "songs"].reduce(into: [:]) { $0[$1] = all[$1] as? [String: Any] }
    }()

    /// As for the stage: `files` is the folder of the player, `own` the one with the person's own files. `stills` has those
    /// of the app's own moments, as `node test/stills.mjs --app` draws them.
    public init(files: URL, own: URL? = nil, stills: URL? = nil) {
        self.files = OwnFiles(root: files, own: own)
        brought = stills.map { OwnFiles(root: $0) }
    }

    /// The person's own pictures and sounds, as the stage learns them.
    public func learn(_ more: [String: [String: Any]]) {
        for (table, own) in more { rows[table, default: [:]].merge(own) { _, new in new } }
    }

    /// The still of a choice or a moment: `picture` and `picture:gold-coin`, `material` and `gold`, `moment` and its id. A
    /// moment that says which picture stands for it has that picture's still, and a picture without one is shown itself.
    public func still(_ kind: String, _ word: String) -> NSImage? {
        let word = (kind == "moment" ? row("moments", word)?["still"] as? String : nil) ?? word
        let parts = word.split(separator: ":", maxSplits: 1).map(String.init)
        let folder = parts.count == 2 ? parts[0] : ["move": "motion", "leave": "motion"][kind] ?? kind
        let name = parts.last ?? ""
        // An emoji's file is named by its code points.
        let file = name.unicodeScalars.allSatisfy(\.isASCII) ? name : name.unicodeScalars.map { String($0.value, radix: 16) }.joined(separator: "-")
        return image("\(folder)/\(file).webp", in: brought) ?? image("built-stored-bytes/stills/\(folder)/\(file).webp", in: files)
            ?? (folder == "picture" ? (row("pictures", name)?["file"] as? String).flatMap { image($0, in: files) } : nil)
    }

    /// The first take of `sound:swish` or `song:party`, and where in the file it begins. Nil while it has no recording.
    public func sound(_ word: String) -> (file: URL, startsMs: Double)? {
        let parts = word.split(separator: ":", maxSplits: 1).map(String.init)
        guard let take = (row(parts.count == 2 ? "\(parts[0])s" : "sounds", parts.last ?? "")?["takes"] as? [[String: Any]])?.first,
              let file = (take["file"] as? String).flatMap(files.inside) else { return nil }
        return (file, (take["starts_ms"] as? NSNumber)?.doubleValue ?? 0)
    }

    private func row(_ table: String, _ id: String) -> [String: Any]? { rows[table]?[id] as? [String: Any] }

    private func image(_ path: String, in folder: OwnFiles?) -> NSImage? {
        if let kept = images.object(forKey: path as NSString) { return kept }
        guard let image = folder?.inside(path).flatMap(NSImage.init(contentsOf:)) else { return nil }
        images.setObject(image, forKey: path as NSString)
        return image
    }
}
