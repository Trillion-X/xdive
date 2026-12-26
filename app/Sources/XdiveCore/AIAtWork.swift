import Foundation

/// One AI at work on this computer, as the service tells it (`ais:doing`). `say` is always one of our own few words, so it
/// may be shown to anybody who sees the screen. What it does exactly is only in `Detail`, asked for one AI at a time.
public struct AIAtWork: Codable, Equatable, Identifiable, Sendable {
    /// The chat's own id in its program, and the session behind it when the program keeps both.
    public var id: String
    public var session: String?
    /// The AI that asked this one for help.
    public var parent: String?
    /// The chat's name, when its program gives one, and whose AI it is.
    public var title: String?
    public var provider: String?
    public var state: String
    public var kind: String
    public var say: String
    /// When this step began, in milliseconds since 1970.
    public var since_ms: Double
    /// The same for two AIs that change one file.
    public var same: String?
    /// The names its program's windows carry, and the process that started its connection.
    public var windows: [String]?
    public var pid: Int32?

    public init(id: String, session: String? = nil, parent: String? = nil, title: String? = nil, provider: String? = nil, state: String = "working", kind: String = "work", say: String,
                since_ms: Double = 0, same: String? = nil, windows: [String]? = nil, pid: Int32? = nil) {
        self.id = id
        self.session = session
        self.parent = parent
        self.title = title
        self.provider = provider
        self.state = state
        self.kind = kind
        self.say = say
        self.since_ms = since_ms
        self.same = same
        self.windows = windows
        self.pid = pid
    }

    public var isWorking: Bool { state == "working" }
    public var needsYou: Bool { state == "needs-you" }
    public var isDone: Bool { state == "finished" }

    /// The public activity feed carries only a short description. A private question stays in the local view.
    public var outcome: String? {
        if isDone { return "Done" }
        guard state == "failed" else { return nil }
        let line = say.split(whereSeparator: \.isNewline).first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? ""
        return line.isEmpty || line == "Got stuck" || line == "Failed" ? "The task stopped before it finished." : line
    }

    /// Every row that can be read. One that cannot is left out alone.
    public static func rows(in event: [String: Any]) -> [AIAtWork] {
        (event["rows"] as? [Any] ?? []).compactMap { row in
            guard JSONSerialization.isValidJSONObject(row), let data = try? JSONSerialization.data(withJSONObject: row) else { return nil }
            return try? JSONDecoder().decode(AIAtWork.self, from: data)
        }
    }

    /// Is it this AI's work? An actor carries the session or the chat's id; one that never connected is named after the chat.
    public func isWork(of actor: ActorSeen) -> Bool {
        actor.id == "session:\(id)" || actor.sessionId.map { $0 == id || $0 == session } == true
    }

    /// What one AI is doing exactly. Only its owner's app asks for it, and only while the owner rests on its cursor.
    public struct Detail: Decodable, Equatable, Sendable {
        public var title: String?
        public var what: String?
        public var since_ms: Double

        public init(title: String? = nil, what: String? = nil, since_ms: Double) {
            self.title = title
            self.what = what
            self.since_ms = since_ms
        }

        /// The chat's name, then what exactly and for how long.
        public func lines(now: Date = Date()) -> [String] {
            let seconds = max(0, Int(now.timeIntervalSince1970 - since_ms / 1000))
            let time = seconds < 60 ? "\(seconds) s" : seconds < 3600 ? "\(seconds / 60) min" : "\(seconds / 3600) h \(seconds / 60 % 60) min"
            let words = { (text: String?) in text?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty }
            return [words(title), [words(what), time].compactMap { $0 }.joined(separator: " · ")].compactMap { $0 }
        }
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
