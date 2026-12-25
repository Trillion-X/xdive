import Foundation

/// Puts one entry into a settings file somebody else wrote, and leaves every other character of it as it was: their order, their
/// spaces, their comments. Nothing is written unless what comes out reads as the same settings with only that entry changed.
enum JSONText {
    struct Unreadable: LocalizedError {
        var errorDescription: String? { "its settings have something in them that xdive can’t read, so nothing was changed" }
    }

    /// `text` with `entry` as `inner` in the object `outer`. An empty text becomes a whole file.
    static func put(_ entry: [String: Any], as inner: String, in outer: String, of text: String) throws -> String {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "{}\n" : text
        guard var wanted = read(text) else { throw Unreadable() }
        if let there = wanted[outer], !(there is [String: Any]) { throw Unreadable() }
        var servers = wanted[outer] as? [String: Any] ?? [:]
        servers[inner] = entry
        wanted[outer] = servers

        var scan = Scan(bytes: Array(text.utf8))
        scan.blank()
        let start = scan.at, body = try json(entry), found = try scan.find(outer, inObjectAt: start)
        let change: (at: Range<Int>, text: String)
        if let list = found.value {
            let own = try scan.find(inner, inObjectAt: list.lowerBound)
            change = own.value.map { ($0, body) } ?? (after(list.lowerBound), "\n    \"\(inner)\": \(body)\(own.isEmpty ? "\n  " : ",")")
        } else {
            change = (after(start), "\n  \"\(outer)\": {\n    \"\(inner)\": \(body)\n  }\(found.isEmpty ? "\n" : ",")")
        }
        var bytes = scan.bytes
        bytes.replaceSubrange(change.at, with: Array(change.text.utf8))
        let out = String(decoding: bytes, as: UTF8.self)
        guard let now = read(out), (now as NSDictionary).isEqual(to: wanted) else { throw Unreadable() }
        return out
    }

    /// Settings files may have comments and a comma after the last entry.
    static func read(_ text: String) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: Data(text.utf8), options: [.json5Allowed])) as? [String: Any]
    }

    private static func after(_ brace: Int) -> Range<Int> { (brace + 1)..<(brace + 1) }

    private static func json(_ entry: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: entry, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        return String(decoding: data, as: UTF8.self).replacingOccurrences(of: "\n", with: "\n    ")
    }

    /// Walks over JSON without changing it.
    private struct Scan {
        let bytes: [UInt8]
        var at = 0

        init(bytes: [UInt8]) {
            self.bytes = bytes
            if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { at = 3 }
        }

        private var now: UInt8? { at < bytes.count ? bytes[at] : nil }
        private var next: UInt8? { at + 1 < bytes.count ? bytes[at + 1] : nil }

        /// Over spaces, commas and comments.
        mutating func blank() {
            while let byte = now {
                switch (byte, next) {
                case (9...13, _), (32, _), (44, _): at += 1
                case (47, 47): while let byte = now, byte != 10 { at += 1 }
                case (47, 42):
                    at += 2
                    while let byte = now, !(byte == 42 && next == 47) { at += 1 }
                    at += 2
                default: return
                }
            }
        }

        /// Over a word, with or without quotes.
        private mutating func word() -> Range<Int> {
            let from = at
            if let quote = now, quote == 34 || quote == 39 {
                at += 1
                while let byte = now, byte != quote { at += byte == 92 ? 2 : 1 }
                at += 1
            } else {
                while let byte = now, !(9...13).contains(byte), ![32, 44, 47, 58, 91, 93, 123, 125].contains(byte) { at += 1 }
            }
            return from..<min(at, bytes.count)
        }

        /// Over a value with everything in it.
        private mutating func value() -> Range<Int> {
            let from = at
            var deep = 0
            repeat {
                switch now {
                case 123, 91: (deep, at) = (deep + 1, at + 1)
                case 125, 93: (deep, at) = (deep - 1, at + 1)
                case 58: at += 1
                default: if word().isEmpty { at += 1 }
                }
                if deep > 0 { blank() }
            } while deep > 0 && at < bytes.count
            return from..<min(at, bytes.count)
        }

        /// Where the value of a key stands in the object that begins at `start`, and whether nothing is in there.
        mutating func find(_ key: String, inObjectAt start: Int) throws -> (value: Range<Int>?, isEmpty: Bool) {
            at = start
            guard now == 123 else { throw Unreadable() }
            at += 1
            var isEmpty = true
            while true {
                blank()
                guard let byte = now, byte != 125 else { return (nil, isEmpty) }
                isEmpty = false
                let name = word()
                guard !name.isEmpty else { throw Unreadable() }
                blank()
                guard now == 58 else { throw Unreadable() }
                at += 1
                blank()
                let there = value()
                if String(decoding: bytes[name], as: UTF8.self).trimmingCharacters(in: CharacterSet(charactersIn: "\"'")) == key { return (there, false) }
            }
        }
    }
}
