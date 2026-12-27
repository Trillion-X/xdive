import Foundation

/// Plain data, as a moment is written: a word, a number, a list, fields. The maker carries it and shows it, and never
/// needs to know which fields there are.
public enum MomentValue: Hashable, Sendable {
    case none
    case yes(Bool)
    case number(Double)
    case words(String)
    case list([MomentValue])
    case fields([String: MomentValue])

    public var words: String? {
        if case .words(let words) = self { return words }
        return nil
    }

    public var number: Double? {
        if case .number(let number) = self { return number }
        return nil
    }

    public var list: [MomentValue] {
        if case .list(let list) = self { return list }
        return []
    }

    public subscript(_ field: String) -> MomentValue {
        if case .fields(let fields) = self { return fields[field] ?? .none }
        return .none
    }

    /// From what `JSONSerialization` gives. What isn't plain data becomes nothing.
    public init(any: Any?) {
        switch any {
        case let words as String: self = .words(words)
        case let number as NSNumber: self = CFGetTypeID(number) == CFBooleanGetTypeID() ? .yes(number.boolValue) : .number(number.doubleValue)
        case let list as [Any]: self = .list(list.map { MomentValue(any: $0) })
        case let fields as [String: Any]: self = .fields(fields.mapValues { MomentValue(any: $0) })
        default: self = .none
        }
    }

    /// For `JSONSerialization`, and for the Mac stage, which takes a row as `[String: Any]`.
    public var any: Any {
        switch self {
        case .none: return NSNull()
        case .yes(let yes): return yes
        // A whole number stays one, so 4000 isn't written as 4000.0.
        case .number(let number): return Int(exactly: number).map { $0 as Any } ?? number
        case .words(let words): return words
        case .list(let list): return list.map(\.any)
        case .fields(let fields): return fields.mapValues(\.any)
        }
    }
}
