import Foundation

/// The screens of one project, read from its `screens-in-this-project.json` (`trillion.screen-list.v1`).
///
/// The rules are in `tools/screens/README.md` under "One answer for one list", and `read-screen-list.mjs` follows the
/// same ones in the same order. People and `check-screen-list.mjs` own the file, so this side only reads it.
public struct ScreenList: Equatable, Sendable {
    /// A row that cannot be opened. It costs only itself.
    public struct Refused: Equatable, Sendable {
        /// The row's place in `screens`, from 0.
        public let index: Int
        /// Nil when the row has no sound address.
        public let address: String?
        public let says: String
    }

    public static let schema = "trillion.screen-list.v1"

    /// The sound rows, in the file's order. Each address is here once.
    public let screens: [ScreenRow]
    public let refused: [Refused]

    /// Throws when the whole list is refused.
    public init(json: Data) throws {
        var reader = JSONReader(json)
        let list = try reader.read()
        if let whole = reader.faults.first(where: { $0.path.isEmpty }) {
            throw ScreenListError("The screen list \(whole.says).")
        }
        guard case .object(let fields) = list, case .text(Self.schema)? = fields["schema"] else {
            throw ScreenListError("The screen list must say its \"schema\" is \"\(Self.schema)\".")
        }
        guard case .array(let rows)? = fields["screens"] else {
            throw ScreenListError("The screen list needs a list of rows in \"screens\".")
        }

        var faulty: [Int: String] = [:]
        for fault in reader.faults where fault.path.count > 1 && fault.path[0] == "screens" {
            if let index = Int(fault.path[1]), faulty[index] == nil { faulty[index] = fault.says }
        }
        // `\z` and not `$`, which would also accept an address that ends in a line break.
        let shape = try NSRegularExpression(pattern: #"^screen:[a-z0-9][a-z0-9-]*(/[a-z0-9][a-z0-9-]*)+\z"#)
        var taken = Set<String>()
        var screens: [ScreenRow] = []
        var refused: [Refused] = []
        for (index, row) in rows.enumerated() {
            var address: String?
            if case .object(let fields) = row, case .text(let text)? = fields["address"],
               shape.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil {
                address = text
            }
            do {
                if let address, !taken.insert(address).inserted { throw ScreenListError("repeats an address") }
                if let says = faulty[index] { throw ScreenListError(says) }
                screens.append(try ScreenRow(row, address: address))
            } catch let error as ScreenListError {
                refused.append(Refused(index: index, address: address, says: error.sentence))
            }
        }
        self.screens = screens
        self.refused = refused
    }

    public static func load(from url: URL) throws -> ScreenList {
        try ScreenList(json: Data(contentsOf: url))
    }
}

public struct ScreenRow: Equatable, Sendable {
    /// What a screen is made from. Each case is one level, so a row's level and its source cannot disagree.
    /// The first value is a path inside the list's folder: open it with `folder.appendingPathComponent(path)`.
    public enum MadeFrom: Equatable, Sendable {
        /// Level 1: a finished view built with the app.
        case finished(file: String, symbol: String)
        /// Level 2: data only, a path to an A2UI v0.9 recipe.
        case recipe(String)
        /// Level 3: foreign code, opened only while its bytes match `blake3`.
        case page(String, madeBy: String, blake3: String)
    }

    public let address: String
    public let title: String
    public let madeFrom: MadeFrom
    public let opensOn: [String]
    public let openedBy: String?
    /// The web route, for example `/houses`.
    public let path: String?

    public var level: Int {
        switch madeFrom {
        case .finished: 1
        case .recipe: 2
        case .page: 3
        }
    }

    /// Throws what stops the row from being opened anywhere. It judges only what an opener needs.
    fileprivate init(_ row: JSONValue, address: String?) throws {
        guard case .object(let fields) = row else { throw ScreenListError("is not an object") }
        func text(_ name: String, in value: JSONValue?) throws -> String {
            guard case .object(let fields)? = value, case .text(let text)? = fields[name] else {
                throw ScreenListError("needs text in \"\(name)\"")
            }
            return text
        }
        guard let address else { throw ScreenListError("needs an address such as \"screen:my-app/home\"") }
        guard case .number(let level)? = fields["level"], [1, 2, 3].contains(level) else {
            throw ScreenListError("needs level 1, 2 or 3")
        }
        guard case .array(let places)? = fields["opens_on"] else {
            throw ScreenListError("needs a list of places in \"opens_on\"")
        }
        self.address = address
        opensOn = try places.map {
            guard case .text(let place) = $0 else { throw ScreenListError("needs a list of places in \"opens_on\"") }
            return place
        }
        title = try text("title", in: row)
        openedBy = try? text("opened_by", in: row)
        path = try? text("path", in: row)

        let from = fields["made_from"]
        let name = level == 1 ? "file" : level == 2 ? "recipe" : "page"
        let file = try text(name, in: from)
        switch level {
        case 1: madeFrom = .finished(file: file, symbol: try text("symbol", in: from))
        case 2: madeFrom = .recipe(file)
        default: madeFrom = .page(file, madeBy: try text("made_by", in: from), blake3: try text("blake3", in: from))
        }
        guard Self.staysInside(file) else { throw ScreenListError("names a \"\(name)\" outside the list's folder") }
    }

    /// Whether a path, with `.` and `..` worked out, leads to something inside the folder it starts from.
    /// It compares bytes, because a `/` with a combining mark after it is another character to Swift.
    private static func staysInside(_ path: String) -> Bool {
        let bytes = Array(path.utf8)
        let isLetter: (UInt8) -> Bool = { (0x61...0x7A).contains($0 | 0x20) }
        if bytes.first == UInt8(ascii: "/") || bytes.contains(0) || bytes.contains(UInt8(ascii: "\\")) { return false }
        if let colon = bytes.firstIndex(of: UInt8(ascii: ":")), let first = bytes.first, isLetter(first),
           bytes[..<colon].allSatisfy({ isLetter($0) || (0x30...0x39).contains($0) || "+.-".utf8.contains($0) }) {
            return false
        }
        var depth = 0
        for part in bytes.split(separator: UInt8(ascii: "/")) where !part.elementsEqual(".".utf8) {
            depth += part.elementsEqual("..".utf8) ? -1 : 1
            if depth < 0 { return false }
        }
        return depth > 0
    }
}

public struct ScreenListError: LocalizedError, Equatable, Sendable {
    fileprivate let sentence: String
    public var errorDescription: String? { sentence }

    fileprivate init(_ sentence: String) {
        self.sentence = sentence
    }
}

private enum JSONValue {
    case object([String: JSONValue]), array([JSONValue]), text(String), number(Double), other
}

/// Reads JSON exactly as `JSON.parse` does, which no Foundation reader does: they accept a comma after the last item
/// and hide a key written twice. A repeated key keeps its last value, and is a fault.
private struct JSONReader {
    struct Fault {
        /// Where the value that holds the fault is.
        let path: [String]
        let says: String
    }

    private static let deepest = 100
    private let bytes: [UInt8]
    private var at = 0
    private var path: [String] = []
    private(set) var faults: [Fault] = []

    init(_ data: Data) {
        let mark: [UInt8] = [0xEF, 0xBB, 0xBF]
        bytes = Array(String(decoding: data.starts(with: mark) ? data.dropFirst(3) : data, as: UTF8.self).utf8)
    }

    mutating func read() throws -> JSONValue {
        let value = try value()
        guard at == bytes.count else { throw unreadable() }
        return value
    }

    private func unreadable() -> ScreenListError {
        let line = bytes[..<min(at, bytes.count)].reduce(1) { $1 == UInt8(ascii: "\n") ? $0 + 1 : $0 }
        return ScreenListError("The screen list could not be read: line \(line) is not JSON.")
    }

    private mutating func skip() {
        while at < bytes.count, [0x20, 0x0A, 0x0D, 0x09].contains(bytes[at]) { at += 1 }
    }

    private mutating func take(_ word: StaticString) -> Bool {
        let end = at + word.utf8CodeUnitCount
        guard end <= bytes.count, (at..<end).allSatisfy({ bytes[$0] == word.utf8Start[$0 - at] }) else { return false }
        at = end
        return true
    }

    /// A value and the space on both sides of it.
    private mutating func value() throws -> JSONValue {
        skip()
        defer { skip() }
        guard at < bytes.count else { throw unreadable() }
        switch bytes[at] {
        case UInt8(ascii: "{"): return .object(try object())
        case UInt8(ascii: "["): return .array(try array())
        case UInt8(ascii: "\""): return .text(try string())
        default:
            if take("true") || take("false") || take("null") { return .other }
            return .number(try number())
        }
    }

    private mutating func open() throws {
        guard path.count < Self.deepest else {
            throw ScreenListError("The screen list could not be read: it nests more than \(Self.deepest) deep.")
        }
        at += 1
        skip()
    }

    private mutating func object() throws -> [String: JSONValue] {
        try open()
        var fields: [String: JSONValue] = [:]
        var seen = Set<[UInt8]>()
        if take("}") { return fields }
        repeat {
            skip()
            guard at < bytes.count, bytes[at] == UInt8(ascii: "\"") else { throw unreadable() }
            let key = try string()
            if !seen.insert(Array(key.utf8)).inserted { faults.append(Fault(path: path, says: "writes \"\(key)\" twice")) }
            skip()
            guard take(":") else { throw unreadable() }
            path.append(key)
            fields[key] = try value()
            path.removeLast()
        } while take(",")
        guard take("}") else { throw unreadable() }
        return fields
    }

    private mutating func array() throws -> [JSONValue] {
        try open()
        var items: [JSONValue] = []
        if take("]") { return items }
        repeat {
            path.append(String(items.count))
            items.append(try value())
            path.removeLast()
        } while take(",")
        guard take("]") else { throw unreadable() }
        return items
    }

    private mutating func string() throws -> String {
        at += 1
        var units: [UInt16] = []
        var start = at
        while true {
            guard at < bytes.count, bytes[at] >= 0x20 else { throw unreadable() }
            let byte = bytes[at]
            guard byte == UInt8(ascii: "\"") || byte == UInt8(ascii: "\\") else { at += 1; continue }
            let plain = String(decoding: bytes[start..<at], as: UTF8.self)
            at += 1
            if byte == UInt8(ascii: "\""), units.isEmpty { return plain }
            units += plain.utf16
            if byte == UInt8(ascii: "\"") { break }
            units.append(try escape())
            start = at
        }
        let text = String(decoding: units, as: UTF16.self)
        // Swift text cannot hold half a character, so it was replaced.
        if !text.utf16.elementsEqual(units) { faults.append(Fault(path: path, says: "has text with half a character in it")) }
        return text
    }

    private mutating func escape() throws -> UInt16 {
        guard at < bytes.count else { throw unreadable() }
        let byte = bytes[at]
        at += 1
        switch byte {
        case UInt8(ascii: "\""), UInt8(ascii: "\\"), UInt8(ascii: "/"): return UInt16(byte)
        case UInt8(ascii: "b"): return 0x08
        case UInt8(ascii: "f"): return 0x0C
        case UInt8(ascii: "n"): return 0x0A
        case UInt8(ascii: "r"): return 0x0D
        case UInt8(ascii: "t"): return 0x09
        case UInt8(ascii: "u"):
            var unit: UInt16 = 0
            for _ in 0..<4 {
                guard at < bytes.count, let digit = Character(Unicode.Scalar(bytes[at])).hexDigitValue else { throw unreadable() }
                unit = unit << 4 | UInt16(digit)
                at += 1
            }
            return unit
        default: throw unreadable()
        }
    }

    private mutating func number() throws -> Double {
        let start = at
        _ = take("-")
        if !take("0") { try digits() }
        if take(".") { try digits() }
        if take("e") || take("E") {
            if !take("+") { _ = take("-") }
            try digits()
        }
        return Double(String(decoding: bytes[start..<at], as: UTF8.self)) ?? .infinity
    }

    private mutating func digits() throws {
        let start = at
        while at < bytes.count, (0x30...0x39).contains(bytes[at]) { at += 1 }
        guard at > start else { throw unreadable() }
    }
}
