// ScreenLookMacChrome/QuietHours.swift
//
// Quiet hours, the same shape and answers as the rules side (tools/route-alerts-and-chimes/do-work/quiet-hours.mjs):
//   days   ISO weekdays, 1 = Monday ... 7 = Sunday
//   start  "HH:MM" in 24-hour time; end is exclusive
//   A row whose end is earlier than its start runs past midnight and belongs to the day it started.
// The clock and the day are read in the calendar the caller gives. Pure Foundation.
// Both sides read the same cases: tools/route-alerts-and-chimes/test/quiet-hours-cases.json.

import Foundation

/// One quiet-hours row, as the rules side writes it.
public struct QuietHoursRow: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var label: String
    /// ISO weekdays: 1 = Monday ... 7 = Sunday.
    public var days: [Int]
    /// "HH:MM"
    public var start: String
    /// "HH:MM", exclusive.
    public var end: String
    public var enabled: Bool

    public init(id: String, label: String, days: [Int], start: String, end: String, enabled: Bool = true) {
        self.id = id
        self.label = label
        self.days = days
        self.start = start
        self.end = end
        self.enabled = enabled
    }
}

/// One window of the second app's `chimes-schedules.json` (its names: day names, start_hhmm, end_hhmm, posture).
public struct VoiceScheduleWindow: Codable, Equatable, Sendable {
    public var id: String?
    public var label: String?
    public var days: [String]?
    public var startHHMM: String?
    public var endHHMM: String?
    public var posture: String?
    public var enabled: Bool?

    enum CodingKeys: String, CodingKey {
        case id, label, days, posture, enabled
        case startHHMM = "start_hhmm"
        case endHHMM = "end_hhmm"
    }

    public init(
        id: String? = nil,
        label: String? = nil,
        days: [String]? = nil,
        startHHMM: String? = nil,
        endHHMM: String? = nil,
        posture: String? = nil,
        enabled: Bool? = nil
    ) {
        self.id = id
        self.label = label
        self.days = days
        self.startHHMM = startHHMM
        self.endHHMM = endHHMM
        self.posture = posture
        self.enabled = enabled
    }
}

public enum QuietHours {
    /// Postures that do not ask for quiet. Any other posture counts as quiet.
    static let openPostures: Set<String> = ["open", "available", "free", "knock", "ask", "request"]

    static let weekdayNumbers: [String: Int] = ["mon": 1, "tue": 2, "wed": 3, "thu": 4, "fri": 5, "sat": 6, "sun": 7]

    /// "22:00" -> 1320. Nil unless the text is `H` or `HH`, a colon, `MM`, with an hour 0-23 and a minute 0-59.
    public static func clockMinutes(_ text: String) -> Int? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let hourText = parts[0]
        let minuteText = parts[1]
        guard (1...2).contains(hourText.count), hourText.allSatisfy(\.isASCIIDigit),
              minuteText.count == 2, minuteText.allSatisfy(\.isASCIIDigit),
              let hour = Int(hourText), let minute = Int(minuteText),
              hour <= 23, minute <= 59
        else {
            return nil
        }
        return hour * 60 + minute
    }

    public static func isActive(_ row: QuietHoursRow, at date: Date, calendar: Calendar) -> Bool {
        guard row.enabled,
              let start = clockMinutes(row.start),
              let end = clockMinutes(row.end)
        else {
            return false
        }
        let parts = calendar.dateComponents([.weekday, .hour, .minute], from: date)
        guard let weekday = parts.weekday, let hour = parts.hour, let minute = parts.minute else { return false }
        // Calendar: 1 = Sunday. ISO: 7 = Sunday.
        let isoWeekday = weekday == 1 ? 7 : weekday - 1
        let yesterday = isoWeekday == 1 ? 7 : isoWeekday - 1
        let clock = hour * 60 + minute
        let today = row.days.contains(isoWeekday)
        if start < end {
            return today && clock >= start && clock < end
        }
        return (today && clock >= start) || (row.days.contains(yesterday) && clock < end)
    }

    /// The first active row in list order, or nil.
    public static func activeRow(in rows: [QuietHoursRow], at date: Date, calendar: Calendar) -> QuietHoursRow? {
        rows.first { isActive($0, at: date, calendar: calendar) }
    }

    /// The second app's schedule windows as quiet-hour rows. Windows whose posture does not ask for quiet are dropped;
    /// rows with a bad clock or no valid day are dropped. Mirrors `quietHoursFromVoiceSchedules` on the rules side.
    public static func rows(fromVoiceSchedules windows: [VoiceScheduleWindow]) -> [QuietHoursRow] {
        windows.compactMap { window in
            let posture = (window.posture ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if openPostures.contains(posture) { return nil }
            let days = (window.days ?? []).compactMap { weekdayNumbers[$0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()] }
            return normalized(
                id: window.id ?? "",
                label: window.label ?? "",
                days: days,
                start: window.startHHMM ?? "",
                end: window.endHHMM ?? "",
                enabled: window.enabled ?? true,
                index: 0
            )
        }
    }

    /// The second app's `chimes-schedules.json` document, read into quiet-hour rows. Empty when the document has no schedules.
    public static func rows(fromVoiceScheduleDocument data: Data) -> [QuietHoursRow] {
        struct Document: Decodable {
            let schedules: [VoiceScheduleWindow]
        }
        guard let document = try? JSONDecoder().decode(Document.self, from: data) else { return [] }
        return rows(fromVoiceSchedules: document.schedules)
    }

    /// One row in the shape above, or nil when its clock or days are not valid. Ids and labels are cleaned the same way
    /// as on the rules side: id characters outside letters, digits, `.`, `_`, `:` and `-` become `-`.
    static func normalized(
        id: String,
        label: String,
        days: [Int],
        start: String,
        end: String,
        enabled: Bool,
        index: Int
    ) -> QuietHoursRow? {
        guard let startMinutes = clockMinutes(start), let endMinutes = clockMinutes(end) else { return nil }
        let cleanDays = Array(Set(days.filter { (1...7).contains($0) })).sorted()
        guard !cleanDays.isEmpty else { return nil }

        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._:-")
        let cleanID = String(id.trimmingCharacters(in: .whitespacesAndNewlines).map { allowed.contains($0) ? $0 : "-" }.prefix(80))
        let cleanLabel = String(label.trimmingCharacters(in: .whitespacesAndNewlines).prefix(96))

        return QuietHoursRow(
            id: cleanID.isEmpty ? "quiet-\(index + 1)" : cleanID,
            label: cleanLabel.isEmpty ? "Quiet hours" : cleanLabel,
            days: cleanDays,
            start: clockText(startMinutes),
            end: clockText(endMinutes),
            enabled: enabled
        )
    }

    private static func clockText(_ minutes: Int) -> String {
        let hour = minutes / 60
        let minute = minutes % 60
        return "\(hour < 10 ? "0" : "")\(hour):\(minute < 10 ? "0" : "")\(minute)"
    }
}

private extension Character {
    var isASCIIDigit: Bool {
        guard let ascii = asciiValue else { return false }
        return ascii >= 48 && ascii <= 57
    }
}
