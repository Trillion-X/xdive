// tools/screen-look/do-work/swift/Sources/ScreenLookMacChrome/Notices/NoticeCenter.swift
//
// PURPOSE
//   The notice list for a Mac app: who wrote to the person, what each AI is doing (working, idle, finished, needs them,
//   or what it just said), and in the livestream app the questions, donations, likes and clips. It gives the same answers
//   as the web center for the same records: tools/ui/show/notifications/test/center-cases.json holds the steps both must pass.
//
// NON-NEGOTIABLE INVARIANTS
//   1. A record with an id already held updates that one. So does a record whose key the list holds, settled or
//      running (an AI's one row): never a second one. A key update that changes state or kind reads as news.
//   2. Running work never expires and is never cut by the limit; running work is never grouped.
//   3. Repeats of one `group` (settled records) are one row with a count, the first and last time. A record's own
//      `count` says how many repeats it stands for, and `since` when the first of them happened.
//   4. Quiet records (the record's `quiet`, or a kind row with `"place": "quiet"`) never raise the unread count.
//   5. Rows are kept newest first by the time they show, ties newest arrival first. What runs keeps its place, what
//      settles or gets another time goes where that time puts it, and nothing else moves a row. Work that ends without
//      saying when ended now. A clock that jumps back changes only the time of records that have no `at` of their own.
//   6. The list is cut at the app's limit, oldest settled rows first.
//   7. It publishes only what changed: `rows` and `unreadCount` are assigned only when their value differs.
//   8. Saving and loading are functions the app gives. Nothing here touches a file, a network or a clock by itself.

import Combine
import Foundation

/// The identity of one row: a single notice, or a group of repeats.
public enum NoticeRowID: Hashable, Sendable {
    case record(String)
    case group(String)
}

/// One line of the list: a single notice, or every settled repeat of one group. Members are newest first.
public struct NoticeRow: Equatable, Identifiable, Sendable {
    public let id: NoticeRowID
    public let members: [NoticeRecord]
    /// How the newest member's kind is drawn and counted.
    public let look: NoticeLook
    /// Some member is unread and not quiet.
    public let unread: Bool

    public var latest: NoticeRecord { members[0] }
    /// The repeats the row stands for: each member's own count, added up.
    public var count: Int { members.reduce(0) { $0 + $1.repeats } }
    public var firstAt: Double { members.map(\.firstAt).min() ?? latest.at }
    public var lastAt: Double { members.map(\.at).max() ?? latest.at }
}

/// The filters the list offers. `all` is always shown; the others only when something is in them.
public enum NoticeFilter: String, CaseIterable, Sendable {
    case all, unread, problems, servers
}

@MainActor
public final class NoticeCenter: ObservableObject {
    /// The most repeats one group keeps. The count stops here, so a warning that repeats for months cannot grow without end.
    public static let groupLimit = 1000

    @Published public private(set) var rows: [NoticeRow] = []
    /// Rows with a dot: a row counts once however many notices it holds (500 repeats in one row are 1).
    @Published public private(set) var unreadCount = 0

    private let kinds: NoticeKinds
    private let limit: Int
    private let now: () -> Double
    private let dayOf: (Double) -> String
    private let lasts: (NoticeRecord) -> Bool
    private let save: (Data) -> Void
    /// Every held record, newest first.
    private var records: [NoticeRecord] = []

    /// - Parameters:
    ///   - limit: how many rows the list keeps.
    ///   - now: the clock, in milliseconds since the epoch; used only for a record that has no `at`.
    ///   - lasts: which records are saved. A row that only says how something is right now need not be.
    ///   - load: the saved list (the same JSON `save` gives), read once at start.
    ///   - save: receives every record that lasts, each time one of them changes.
    public init(kinds: NoticeKinds, limit: Int, now: @escaping () -> Double = { Date().timeIntervalSince1970 * 1000 },
                dayOf: @escaping (Double) -> String = NoticeCenter.calendarDay,
                lasts: @escaping (NoticeRecord) -> Bool = { _ in true },
                load: () -> Data? = { nil }, save: @escaping (Data) -> Void = { _ in }) {
        self.kinds = kinds
        self.limit = max(1, limit)
        self.now = now
        self.dayOf = dayOf
        self.lasts = lasts
        self.save = save
        if let data = load() { _ = absorb(data) }
        trimGroups()
        cutToLimit()
        rows = computeRows()
        unreadCount = rows.filter(\.unread).count
    }

    /// The SF Symbol for an action's icon name, nil when the symbols file has no row for it.
    public func actionSymbol(forIcon icon: String) -> String? { kinds.actionSymbol(forIcon: icon) }

    /// Takes one record or a list of records as the web center writes them. Returns how many were taken; an item that
    /// is not a record (no id) is skipped, and nothing else in it stops the others.
    @discardableResult
    public func take(_ json: Data) -> Int {
        var taken = 0
        change { taken = absorb(json) }
        return taken
    }

    /// Sets one notice read or unread (a single notice, or one under an open group).
    public func setRead(_ id: String, _ read: Bool) {
        change {
            for index in records.indices where records[index].id == id { records[index].read = read }
        }
    }

    /// Sets every notice of a row read or unread.
    public func setRowRead(_ row: NoticeRowID, _ read: Bool) {
        let ids = Set(rows.first { $0.id == row }?.members.map(\.id) ?? [])
        change {
            for index in records.indices where ids.contains(records[index].id) { records[index].read = read }
        }
    }

    public func markAllRead() {
        change {
            for index in records.indices { records[index].read = true }
        }
    }

    /// The caller's store no longer holds these notices (the server removed them, say): they leave the list, running or
    /// not, and the count follows. The web center's `forget`, given a set of ids here instead of one.
    public func forget(ids: Set<String>) {
        change { records.removeAll { ids.contains($0.id) } }
    }

    /// The row's press. A single notice is read and its press action is returned for the caller to run. A group only
    /// opens under the list: nothing changes and nil comes back.
    @discardableResult
    public func press(_ row: NoticeRowID) -> NoticeAction? {
        guard case .record = row, let target = rows.first(where: { $0.id == row }) else { return nil }
        let action = target.latest.actions.first { $0.press == true }
        setRowRead(row, true)
        return action
    }

    /// The rows one filter keeps, in list order. All leaves out the quiet kinds, which live under their own place (Servers).
    public func rows(for filter: NoticeFilter) -> [NoticeRow] {
        switch filter {
        case .all: return rows.filter { !$0.look.quiet }
        case .unread: return rows.filter(\.unread)
        case .problems: return rows.filter { $0.look.problem }
        case .servers: return rows.filter { $0.look.server }
        }
    }

    /// `all` always; each other filter only when it has a row.
    public var shownFilters: [NoticeFilter] {
        NoticeFilter.allCases.filter { $0 == .all || !rows(for: $0).isEmpty }
    }

    // MARK: - Internals

    /// Runs one change, then trims, saves when the records changed, and publishes only the parts that differ.
    private func change(_ body: () -> Void) {
        let before = records
        body()
        trimGroups()
        cutToLimit()
        let lasting = records.filter(lasts)
        if lasting != before.filter(lasts), let data = try? JSONEncoder().encode(lasting) { save(data) }
        let next = computeRows()
        if next != rows { rows = next }
        let unread = next.filter(\.unread).count
        if unread != unreadCount { unreadCount = unread }
    }

    private func isQuiet(_ record: NoticeRecord) -> Bool {
        record.quiet || kinds.look(for: record.kind).quiet
    }

    /// Reads the JSON the caller gave: one record or a list. Returns how many records it placed. An item with no id is skipped.
    private func absorb(_ json: Data) -> Int {
        guard let any = try? JSONSerialization.jsonObject(with: json, options: [.fragmentsAllowed]) else { return 0 }
        let items: [Any] = (any as? [Any]) ?? [any]
        var taken = 0
        for item in items {
            guard let object = item as? [String: Any], let id = object["id"] as? String, !id.isEmpty else { continue }
            // The held record with this id is updated by what it says. Else the held record with this key is, whatever
            // state it is in (a running transfer, an AI's one row). Else a new record.
            if let index = records.firstIndex(where: { $0.id == id }) {
                guard let next = NoticeRecord.merged(records[index], with: object, now: now(), byKey: false) else { continue }
                replace(index, with: next)
            } else if let key = object["key"] as? String, !key.isEmpty, let index = records.firstIndex(where: { $0.key == key }) {
                guard let next = NoticeRecord.merged(records[index], with: object, now: now(), byKey: true) else { continue }
                replace(index, with: next)
            } else if let record = NoticeRecord.parse(object, now: now()) {
                insert(record)
            } else {
                continue
            }
            taken += 1
        }
        return taken
    }

    /// What runs keeps its place. What settles goes where its time puts it, and so does a settled one that gets another
    /// time. Nothing else moves a row.
    private func replace(_ index: Int, with next: NoticeRecord) {
        let held = records[index]
        guard !next.running, held.running || held.at != next.at else { records[index] = next; return }
        records.remove(at: index)
        insert(next)
    }

    private func insert(_ record: NoticeRecord) {
        let index = records.firstIndex { $0.at <= record.at } ?? records.count
        records.insert(record, at: index)
    }

    /// Keeps the newest `groupLimit` settled repeats of each group.
    private func trimGroups() {
        var seen: [String: Int] = [:]
        var kept: [NoticeRecord] = []
        kept.reserveCapacity(records.count)
        for record in records {
            if let key = record.rowKey, !record.running {
                let count = seen[key, default: 0]
                if count >= Self.groupLimit { continue }
                seen[key] = count + 1
            }
            kept.append(record)
        }
        records = kept
    }

    /// Drops the oldest settled rows (all their members) until the list is within the limit. Running rows are never cut.
    private func cutToLimit() {
        var excess = computeRows().count - limit
        guard excess > 0 else { return }
        var dropped = Set<String>()
        for row in computeRows().reversed() {
            guard excess > 0 else { break }
            if row.members.contains(where: \.running) { continue }
            dropped.formUnion(row.members.map(\.id))
            excess -= 1
        }
        records.removeAll { dropped.contains($0.id) }
    }

    private func computeRows() -> [NoticeRow] {
        var groupRow: [String: Int] = [:]
        var built: [[NoticeRecord]] = []
        for record in records {
            if !record.running, let key = record.rowKey {
                if let index = groupRow[key] {
                    built[index].append(record)
                    continue
                }
                groupRow[key] = built.count
            }
            built.append([record])
        }
        let rows = built.map { members in
            let latest = members[0]
            let id: NoticeRowID = latest.running ? .record(latest.id) : latest.rowKey.map(NoticeRowID.group) ?? .record(latest.id)
            let unread = members.contains { !$0.read && !isQuiet($0) }
            return NoticeRow(id: id, members: members, look: kinds.look(for: latest.kind), unread: unread)
        }
        return dayOrdered(rows)
    }

    /// The day a time falls on, in the device's calendar; rows of one day are kept together.
    public nonisolated static func calendarDay(_ milliseconds: Double) -> String {
        let day = Calendar.current.startOfDay(for: Date(timeIntervalSince1970: milliseconds / 1000))
        return String(Int(day.timeIntervalSince1970))
    }

    /// Rows in their order, with each day's rows kept together (days newest first, as the rows came), and within a day
    /// the rows whose kind asks the person for something before the rest. Within each group the order is unchanged.
    private func dayOrdered(_ rows: [NoticeRow]) -> [NoticeRow] {
        var days: [String] = []
        var byDay: [String: [NoticeRow]] = [:]
        for row in rows {
            let day = dayOf(row.lastAt)
            if byDay[day] == nil { days.append(day) }
            byDay[day, default: []].append(row)
        }
        return days.flatMap { day -> [NoticeRow] in
            let inDay = byDay[day] ?? []
            return inDay.filter { $0.look.needs } + inDay.filter { !$0.look.needs }
        }
    }
}
