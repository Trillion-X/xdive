import Foundation

/// What the client remembers about an element when it lists it in an
/// `ax.elements` table, and reads again right before acting on it. Pure
/// value, so the stale check is testable without the Accessibility API.
public struct ElementSnapshot: Equatable, Sendable {
    public var role: String
    /// Title, description, placeholder and identifier: what the element is
    /// called. Its value (typed text, a label's text) is not part of it, so
    /// typing into a field does not make the field stale.
    public var name: String
    /// Frame in Quartz global points: x, y, w, h.
    public var frame: [Double]
    public var enabled: Bool
    public var pid: Int32

    public init(role: String, name: String, frame: [Double], enabled: Bool, pid: Int32) {
        self.role = role
        self.name = name
        self.frame = frame
        self.enabled = enabled
        self.pid = pid
    }

    public var center: (x: Double, y: Double)? {
        guard frame.count == 4 else { return nil }
        return (frame[0] + frame[2] / 2, frame[1] + frame[3] / 2)
    }
}

public enum ElementCheck {
    /// Frames may differ by this much (points) from rounding alone.
    public static let tolerance = 1.0

    /// nil when `now` is still the element the table listed; otherwise why
    /// not (the client reports any of these as `stale_target`).
    public static func changed(_ then: ElementSnapshot, _ now: ElementSnapshot?) -> String? {
        guard let now else { return "element gone" }
        if now.pid != then.pid { return "element in another process" }
        if now.role != then.role { return "role changed" }
        if now.name != then.name { return "label changed" }
        guard now.frame.count == 4, then.frame.count == 4 else { return "frame unknown" }
        for i in 0..<4 where abs(now.frame[i] - then.frame[i]) > tolerance { return "frame changed" }
        return nil
    }
}

/// One listed element: what goes on the wire, plus the client's handle and
/// snapshot for the re-check.
public struct ElementEntry<Ref> {
    public var info: AXElementInfo
    public var actionable: Bool
    public var snapshot: ElementSnapshot
    public var ref: Ref

    public init(info: AXElementInfo, actionable: Bool, snapshot: ElementSnapshot, ref: Ref) {
        self.info = info
        self.actionable = actionable
        self.snapshot = snapshot
        self.ref = ref
    }
}

public enum ElementOrdering {
    public static let defaultLimit = 150

    /// What sits in an open menu, popover, sheet or dialog first (`layer`):
    /// it is on top, and a cap must never cut it for controls behind it.
    /// Then, within each, visible and actionable first (enabled controls,
    /// then disabled ones, then text and images), each group in reading
    /// order; capped at `limit` and numbered from 1. Programs keep the order
    /// the walk gave them (the one in front first) before any of that.
    /// Returns the entries and whether any were cut.
    public static func numbered<Ref>(_ items: [ElementEntry<Ref>], limit: Int = defaultLimit) -> ([ElementEntry<Ref>], Bool) {
        func group(_ e: ElementEntry<Ref>) -> Int {
            (e.info.layer == nil ? 3 : 0) + (e.actionable ? (e.snapshot.enabled ? 0 : 1) : 2)
        }
        let programOrder = Dictionary(items.enumerated().map { ($0.element.info.app ?? "", $0.offset) }, uniquingKeysWith: min)
        let sorted = items.enumerated().sorted { a, b in
            let ka = (programOrder[a.element.info.app ?? ""] ?? 0, group(a.element), a.element.info.y / 8, a.element.info.x, a.offset)
            let kb = (programOrder[b.element.info.app ?? ""] ?? 0, group(b.element), b.element.info.y / 8, b.element.info.x, b.offset)
            return ka < kb
        }.map(\.element)
        var out = Array(sorted.prefix(max(0, limit)))
        for i in out.indices {
            out[i].info.n = i + 1
            out[i].info.enabled = out[i].snapshot.enabled ? nil : false
        }
        return (out, items.count > out.count)
    }
}

/// The client's last few tables, so a command written against a table the
/// brain showed a moment ago still resolves (and is then re-checked).
public struct ElementTableStore<Ref> {
    public var capacity: Int
    public private(set) var order: [String] = []
    var tables: [String: [Int: ElementEntry<Ref>]] = [:]
    var counter = 0

    public init(capacity: Int = 24) { self.capacity = capacity }

    /// Store a numbered table; returns its id. The same elements, names and rects as in one still kept: that one's id, with
    /// the handles read just now.
    public mutating func add(_ entries: [ElementEntry<Ref>]) -> String {
        var byN: [Int: ElementEntry<Ref>] = [:]
        for e in entries { if let n = e.info.n { byN[n] = e } }
        let infos = byN.mapValues(\.info)
        let known = order.last { tables[$0]?.mapValues(\.info) == infos }
        if known == nil { counter += 1 }
        let id = known ?? "e\(counter)"
        tables[id] = byN
        order.removeAll { $0 == id }
        order.append(id)
        while order.count > capacity { tables[order.removeFirst()] = nil }
        return id
    }

    public var latest: String? { order.last }
    /// Everything in the newest table.
    public var newest: [ElementEntry<Ref>] { latest.flatMap { tables[$0] }.map { Array($0.values) } ?? [] }

    public func lookup(table: String, n: Int) -> ElementEntry<Ref>? { tables[table]?[n] }

    public mutating func removeAll() {
        tables.removeAll()
        order.removeAll()
    }
}
