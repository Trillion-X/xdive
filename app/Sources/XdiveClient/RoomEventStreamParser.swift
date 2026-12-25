import Foundation

/// Reads a text/event-stream body one byte at a time. A line ends at LF with an optional CR before it, so CRLF
/// is one line break. Bytes are split into lines before any UTF-8 decoding, so a character cut across network
/// chunks is decoded only once its line is whole. A blank line ends an event; comment lines (leading ':') are ignored.
struct RoomEventStreamParser {
    struct Event: Equatable {
        let name: String
        let data: String
    }

    private var line: [UInt8] = []
    private var name = "message"
    private var data: [String] = []
    private var hasData = false

    /// Takes one byte of the body. Returns an event when a blank line ends one that carried data.
    mutating func accept(_ byte: UInt8) -> Event? {
        guard byte == 0x0A else {
            line.append(byte)
            return nil
        }
        if line.last == 0x0D { line.removeLast() }
        let text = String(decoding: line, as: UTF8.self)
        line.removeAll(keepingCapacity: true)
        return handle(text)
    }

    private mutating func handle(_ text: String) -> Event? {
        if text.isEmpty {
            defer {
                name = "message"
                data = []
                hasData = false
            }
            guard hasData else { return nil }
            return Event(name: name, data: data.joined(separator: "\n"))
        }
        if text.hasPrefix(":") { return nil }
        let field: String
        var value: Substring
        if let colon = text.firstIndex(of: ":") {
            field = String(text[..<colon])
            value = text[text.index(after: colon)...]
            if value.first == " " { value = value.dropFirst() }
        } else {
            field = text
            value = ""
        }
        switch field {
        case "event":
            name = String(value)
        case "data":
            data.append(String(value))
            hasData = true
        default:
            break
        }
        return nil
    }
}
