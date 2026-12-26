import AppKit
import SwiftUI
import XdiveClient

/// Everybody's face as a small picture, for the moments that show one. Each look is drawn once and lies in a file of its own.
@MainActor final class MomentFaces {
    private let folder: URL
    private var drawn: [String: URL] = [:]

    init(folder: URL = FileManager.default.temporaryDirectory.appendingPathComponent("moment-faces-\(ProcessInfo.processInfo.processIdentifier)")) {
        self.folder = folder
    }

    /// `face:Juno` and the file with their face. `ids`: under each name, what xDive draws them by.
    func pieces(_ ids: [String: String]) -> [String: URL] {
        ids.reduce(into: [:]) { $0["face:\($1.key)"] = picture(of: $1.value) }
    }

    private func picture(of id: String) -> URL? {
        let store = AvatarStyleStore.shared
        let look = "\(store.style?.canonicalId ?? "any") \(store.face(for: id)) \(store.character(for: id).map { "\($0)" } ?? "")"
        if let known = drawn[look] { return known }
        let face = ImageRenderer(content: ActorIdentityStack(actorId: id, size: 160, showsLogos: false).environment(\.livingAvatarStatic, true))
        face.scale = 2
        guard let png = face.cgImage.flatMap({ NSBitmapImageRep(cgImage: $0).representation(using: .png, properties: [:]) }) else { return nil }
        let file = folder.appendingPathComponent("\(drawn.count).png")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        guard (try? png.write(to: file)) != nil else { return nil }
        drawn[look] = file
        return file
    }

    /// Whose faces a moment shows as it starts. `face:{name}` is whoever the filled-in blank, the event or the blank's start says,
    /// and `{who}` may be a whole `face:Juno`.
    static func names(in message: [String: Any]) -> Set<String> {
        let row = message["row"] as? [String: Any] ?? [:]
        let starts = (row["blanks"] as? [String: [String: Any]] ?? [:]).compactMapValues { $0["start"] }
        let said = [message["blanks"], message["event"], starts].compactMap { $0 as? [String: Any] }
        func filled(_ word: String) -> String? {
            guard word.hasPrefix("{"), word.hasSuffix("}") else { return word }
            return said.lazy.compactMap { $0[String(word.dropFirst().dropLast())] as? String }.first
        }
        var names: Set<String> = []
        func look(_ value: Any) {
            if let word = (value as? String).map({ filled($0) ?? "" }) {
                guard word.hasPrefix("face:") else { return }
                names.insert(filled(String(word.dropFirst(5))) ?? Moments.you)
            } else if let list = value as? [Any] {
                list.forEach(look)
            } else if let fields = value as? [String: Any] {
                fields.values.forEach(look)
            }
        }
        for part in ["do", "while", "goodbye"] { row[part].map(look) }
        return names
    }
}
