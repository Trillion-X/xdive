import Foundation

/// Splitting and joining of one sealed room message for the data channel: the same numbers and the same frames as
/// show/viewer.js (between `// <room-parts>` and `// </room-parts>`). The numbers are the shared `parts` block of
/// crates/xdive-room/read-data/starting-rows.json; a test fails if they differ.
public enum RoomParts {
    /// One data-channel message stays under this many UTF-8 bytes of payload (16 KB on the wire, with room).
    public static let channelSafeBytes = 12_000
    public static let partMaxCount = 64
    public static let joinMaxUnfinished = 4
    public static let joinMaxBytes = 1_500_000
    public static let joinTimeoutMS = 10_000
    /// The longest sealed wire string: 4 * ceil((message_bytes + 16) / 3) + 1024, with message_bytes 262144.
    public static let maxWireChars = 350_572

    /// The frames for one sealed wire string: the string itself when it fits, else ordered chunks
    /// `{"chunk":{"id","i","n"},"data"}`. Pieces are cut between unicode scalars, never inside one, so joining
    /// the pieces in order gives back the exact wire string.
    public static func split(_ wire: String, id: String) -> [String] {
        if wire.utf8.count <= channelSafeBytes { return [wire] }
        var pieces: [String] = []
        var current = ""
        var bytes = 0
        for scalar in wire.unicodeScalars {
            let piece = String(scalar)
            let size = piece.utf8.count
            if bytes + size > channelSafeBytes {
                pieces.append(current)
                current = ""
                bytes = 0
            }
            current += piece
            bytes += size
        }
        if !current.isEmpty { pieces.append(current) }
        return pieces.enumerated().compactMap { index, data in
            let frame: [String: Any] = ["chunk": ["id": id, "i": index, "n": pieces.count], "data": data]
            guard let json = try? JSONSerialization.data(withJSONObject: frame, options: [.sortedKeys]) else { return nil }
            return String(data: json, encoding: .utf8)
        }
    }
}

/// What a joiner made of one frame.
public enum RoomPartsResult: Equatable {
    /// A complete wire string: a whole message, or the last part that completed a message.
    case whole(String)
    /// Kept, waiting for the other parts.
    case partial
    /// Dropped: a bad frame, or a limit was reached.
    case rejected
}

/// Joins the chunks of one connection. Limits, so nobody can fill this side's memory with halves: at most
/// `RoomParts.joinMaxUnfinished` unfinished messages, at most `RoomParts.joinMaxBytes` of their pieces, a message
/// at most `RoomParts.maxWireChars`, and an unfinished message is dropped after `RoomParts.joinTimeoutMS`.
/// Time is passed in (`at`, in milliseconds), so the timeout is tested without waiting.
public final class RoomPartsJoiner {
    private struct Entry {
        var parts: [String?]
        var got: Int
        var chars: Int
        var bytes: Int
        var startedMS: Double
    }

    private var open: [String: Entry] = [:]
    private var pendingBytes = 0

    public init() {}

    public var pendingCount: Int { open.count }
    public var pendingByteCount: Int { pendingBytes }

    /// Takes one frame as it arrived. A frame that is not a chunk is a whole message.
    public func accept(_ raw: String, at nowMS: Double) -> RoomPartsResult {
        expire(at: nowMS)
        guard let object = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: Any] else {
            return .whole(raw)
        }
        guard let chunk = object["chunk"] as? [String: Any] else { return .whole(raw) }
        guard let id = chunk["id"] as? String, id.count <= 64,
              let i = chunk["i"] as? Int, let n = chunk["n"] as? Int,
              let data = object["data"] as? String
        else { return .rejected }
        guard n >= 2, n <= RoomParts.partMaxCount, i >= 0, i < n else { return .rejected }

        if open[id] == nil {
            if open.count >= RoomParts.joinMaxUnfinished { return .rejected }
            open[id] = Entry(parts: Array(repeating: nil, count: n), got: 0, chars: 0, bytes: 0, startedMS: nowMS)
        }
        guard var entry = open[id], entry.parts.count == n, entry.parts[i] == nil else { return .rejected }

        let size = data.utf8.count
        if pendingBytes + size > RoomParts.joinMaxBytes || entry.chars + data.count > RoomParts.maxWireChars {
            drop(id)
            return .rejected
        }
        entry.parts[i] = data
        entry.got += 1
        entry.chars += data.count
        entry.bytes += size
        pendingBytes += size
        open[id] = entry

        if entry.got == n {
            let whole = entry.parts.compactMap { $0 }.joined()
            drop(id)
            return .whole(whole)
        }
        return .partial
    }

    private func drop(_ id: String) {
        guard let entry = open.removeValue(forKey: id) else { return }
        pendingBytes -= entry.bytes
    }

    private func expire(at nowMS: Double) {
        for (id, entry) in open where nowMS - entry.startedMS >= Double(RoomParts.joinTimeoutMS) {
            drop(id)
        }
    }
}
