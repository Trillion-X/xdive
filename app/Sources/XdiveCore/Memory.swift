import Foundation

/// Older apps saved tasks and preferences. The service sometimes replaced them with one summary.
/// Leave either file alone until the person chooses to clear it in Settings.
public final class MemoryStore {
    public struct Contents: Decodable, Sendable {
        public struct Entry: Decodable, Sendable { public let text: String }
        public var tasks: [Entry] = []
        public var preferences: [Entry] = []
        public var memory: String?
        public init() {}

        private enum CodingKeys: String, CodingKey { case tasks, preferences, memory }

        public init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            tasks = try values.decodeIfPresent([Entry].self, forKey: .tasks) ?? []
            preferences = try values.decodeIfPresent([Entry].self, forKey: .preferences) ?? []
            memory = try values.decodeIfPresent(String.self, forKey: .memory)?.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        public var isEmpty: Bool { tasks.isEmpty && preferences.isEmpty && (memory ?? "").isEmpty }
    }

    public static var defaultDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".xdive")
    }

    public let url: URL

    public init(directory: URL = MemoryStore.defaultDirectory) {
        url = directory.appendingPathComponent("memory.json")
    }

    public func load() -> Contents {
        guard let data = try? Data(contentsOf: url) else { return Contents() }
        return (try? JSONDecoder().decode(Contents.self, from: data)) ?? Contents()
    }

    public func clear() throws {
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
    }
}
