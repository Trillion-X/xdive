// tools/screen-look/do-work/swift/Sources/ScreenLookMacChrome/Notices/NoticeListing.swift
//
// PURPOSE
//   The pure parts of the notice list: which rows are "going on now" and in what part, how the rest split by day, the
//   short time words (now, 2m, 3h, Tue), and the bell's count. No SwiftUI, so the list's order and words are tested.
//
// NON-NEGOTIABLE INVARIANTS
//   1. Running rows are "going on now" and never sit in a day. Group rows are never running.
//   2. A clock that jumps back never shows a negative age: a time after now reads "now".

import Foundation

public enum NoticeNowPart: CaseIterable, Sendable {
    /// Running work that is waiting on the person (its look is attention-toned).
    case needsYou
    /// Running work that is being done now.
    case working
    /// Running work that reports how far it has got (a progress measure).
    case uploads
}

public enum NoticeListing {
    public struct NowGroup: Equatable, Sendable {
        public let part: NoticeNowPart
        public let rows: [NoticeRow]
    }

    public struct DayGroup: Equatable, Sendable {
        /// "Today", "Yesterday", or the date.
        public let label: String
        public let rows: [NoticeRow]
    }

    /// The part a row is in while it is "going on now": attention-toned work that is running or still unread (it waits
    /// on the person), then running work, then running work with a measure. Nil once it is read and no longer running.
    public static func part(of row: NoticeRow) -> NoticeNowPart? {
        if row.look.needs && (row.latest.running || row.unread) { return .needsYou }
        guard row.latest.running else { return nil }
        if row.latest.progress != nil { return .uploads }
        return .working
    }

    /// The rows going on now, grouped needs-you first, then working, then uploads. Parts with no row are left out.
    public static func now(_ rows: [NoticeRow]) -> [NowGroup] {
        NoticeNowPart.allCases.compactMap { part in
            let inPart = rows.filter { Self.part(of: $0) == part }
            return inPart.isEmpty ? nil : NowGroup(part: part, rows: inPart)
        }
    }

    /// The rows not going on now, grouped by the day their latest notice happened, newest day first. Rows keep their order.
    public static func days(_ rows: [NoticeRow], now: Date, calendar: Calendar = .current,
                            dateLabel: (Date) -> String = defaultDateLabel) -> [DayGroup] {
        let today = calendar.startOfDay(for: now)
        let yesterday = calendar.date(byAdding: .day, value: -1, to: today)
        var groups: [DayGroup] = []
        var labelled: [(label: String, rows: [NoticeRow])] = []
        for row in rows where part(of: row) == nil {
            let when = Date(timeIntervalSince1970: row.lastAt / 1000)
            let day = calendar.startOfDay(for: when)
            let label: String
            if day >= today { label = "Today" }
            else if let yesterday, day >= yesterday { label = "Yesterday" }
            else { label = dateLabel(when) }
            if let last = labelled.indices.last, labelled[last].label == label {
                labelled[last].rows.append(row)
            } else {
                labelled.append((label, [row]))
            }
        }
        for entry in labelled { groups.append(DayGroup(label: entry.label, rows: entry.rows)) }
        return groups
    }

    public static func defaultDateLabel(_ date: Date) -> String {
        date.formatted(.dateTime.weekday(.wide).month(.abbreviated).day())
    }

    /// The short time for a row: "now" under a minute (or when the time is ahead of now), "2m", "3h" within a day,
    /// the weekday within the week, else the date.
    public static func ageWords(at milliseconds: Double, now: Date, calendar: Calendar = .current) -> String {
        let when = Date(timeIntervalSince1970: milliseconds / 1000)
        let seconds = now.timeIntervalSince(when)
        if seconds < 60 { return "now" }
        if seconds < 3600 { return "\(Int(seconds / 60))m" }
        if seconds < 86_400 { return "\(Int(seconds / 3600))h" }
        if seconds < 6 * 86_400 { return when.formatted(.dateTime.weekday(.abbreviated)) }
        return when.formatted(.dateTime.month(.abbreviated).day())
    }

    /// One row as one sentence for a screen reader: who, what, when, how many times, and whether it is unread.
    public static func sentence(who: String?, title: String, detail: String?, when: String, count: Int, unread: Bool) -> String {
        var parts: [String] = []
        // A title that begins with the name says it already: "Ada needs you".
        if let who, !who.isEmpty, !title.lowercased().hasPrefix(who.lowercased()) { parts.append(who) }
        parts.append(title.isEmpty ? NoticeKinds.untitled : title)
        if let detail, !detail.isEmpty { parts.append(detail) }
        parts.append(when)
        if count > 1 { parts.append("\(count) times") }
        if unread { parts.append("unread") }
        return parts.joined(separator: ", ") + "."
    }

    /// What the bell shows: the unread count, 99+ at most; nothing at zero.
    public static func bellBadge(unread: Int) -> String? {
        guard unread > 0 else { return nil }
        return unread > 99 ? "99+" : String(unread)
    }
}
