// tools/screen-look/do-work/swift/Sources/ScreenLookMacChrome/Notices/NoticeRecord.swift
//
// PURPOSE
//   One notice, as the web notification center holds it (tools/ui/show/notifications/notification-center.ts), with the
//   same field names, so a record the web writes reads here unchanged. Reading is lenient: an unknown field is ignored,
//   a field of the wrong type is left out, and a record with no id is not a record at all.
//
// NON-NEGOTIABLE INVARIANTS
//   1. Reading never throws and never drops a record for a field it does not know.
//   2. An update merges into the held record: a field the update does not mention keeps its value (the web's
//      `{...stored, ...input}`), and a finish (running work that is no longer running) clears its progress and reads as news.
//      Work that ends without saying when ended now.

import Foundation

public struct NoticeFace: Codable, Equatable, Sendable {
    public var name: String
    /// Who it is, for the face drawn when they have no picture: the same id is the same face in every app. Nil: the name.
    public var id: String?
    public var picture: String?
    public var provider: String?
    /// A word from the accent tones (such as "hold"): the name is drawn in that colour. Nil: the header's own colour.
    public var tone: String?

    public init(name: String, id: String? = nil, picture: String? = nil, provider: String? = nil, tone: String? = nil) {
        self.name = name; self.id = id; self.picture = picture; self.provider = provider; self.tone = tone
    }
}

public struct NoticeChip: Codable, Equatable, Sendable {
    public var text: String
    public var tone: String?

    public init(text: String, tone: String? = nil) {
        self.text = text; self.tone = tone
    }
}

public struct NoticeProgress: Codable, Equatable, Sendable {
    /// 0...1, or nil when the amount is not known yet.
    public var value: Double?
    public var label: String?
}

/// An action that asks for words first (a reply): its field opens in the row, and Send runs the action with them.
public struct NoticeAsk: Codable, Equatable, Sendable {
    public var placeholder: String?
    public var button: String?
}

public struct NoticeAction: Codable, Equatable, Sendable {
    public var id: String
    public var label: String
    public var icon: String?
    public var danger: Bool?
    public var input: NoticeAsk?
    public var dismisses: Bool?
    /// The row's own press: pressing the row runs it, and it is not drawn as a button.
    public var press: Bool?
    /// A word from the accent tones (such as "canopy"): an icon button is drawn in that colour. Nil: the card's own ink.
    public var tone: String?

    public init(id: String, label: String, icon: String? = nil, danger: Bool? = nil, input: NoticeAsk? = nil, dismisses: Bool? = nil,
                press: Bool? = nil, tone: String? = nil) {
        self.id = id; self.label = label; self.icon = icon; self.danger = danger; self.input = input; self.dismisses = dismisses
        self.press = press; self.tone = tone
    }
}

public struct NoticeRecord: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    /// The caller's identity for one ongoing thing: a record with the same key is updated, never doubled.
    public var key: String?
    /// Repeats of one group are one row with a count.
    public var group: String?
    public var kind: String
    public var title: String
    public var detail: String?
    public var expandedText: String?
    public var face: NoticeFace?
    public var chips: [NoticeChip]
    public var progress: NoticeProgress?
    public var running: Bool
    public var working: Bool?
    public var actions: [NoticeAction]
    /// When it happened, in milliseconds since the epoch, as the web center writes it.
    public var at: Double
    public var read: Bool
    /// Background work the person did not start: it never raises the unread count.
    public var quiet: Bool
    /// The id of the thing it is about in the caller's store.
    public var about: String?
    /// How many repeats this one record stands for (a server's count of one warning). Nil is 1.
    public var count: Int?
    /// When the first of its repeats happened, in milliseconds since the epoch. Nil is `at`.
    public var since: Double?

    public init(id: String, key: String? = nil, group: String? = nil, kind: String = "info", title: String = "",
                detail: String? = nil, face: NoticeFace? = nil, chips: [NoticeChip] = [], progress: NoticeProgress? = nil,
                running: Bool = false, working: Bool? = nil, actions: [NoticeAction] = [], at: Double, read: Bool = false,
                quiet: Bool = false, about: String? = nil, count: Int? = nil, since: Double? = nil) {
        self.id = id; self.key = key; self.group = group; self.kind = kind; self.title = title; self.detail = detail
        self.face = face; self.chips = chips; self.progress = progress; self.running = running; self.working = working
        self.actions = actions; self.at = at; self.read = read; self.quiet = quiet; self.about = about
        self.count = count; self.since = since
    }

    /// The repeats this record stands for, at least one.
    public var repeats: Int { max(1, count ?? 1) }
    /// When its first repeat happened: `since`, else `at`.
    public var firstAt: Double { since ?? at }
    /// The key that makes a row of records: their group, else the thing they are about. Nil: a row of its own.
    public var rowKey: String? { group ?? about.map { "about:" + $0 } }
}

extension NoticeRecord {
    /// Reads one record as the web center writes it. Nil only when there is no id. `now` stands in for a missing `at`.
    static func parse(_ object: [String: Any], now: Double) -> NoticeRecord? {
        guard let id = text(object["id"]), !id.isEmpty else { return nil }
        let progress = progressOf(object["progress"])
        // The web rule: a notice is running when it says so, or when it has progress.
        let running = (object["running"] as? Bool ?? false) || progress != nil
        let quiet = object["quiet"] as? Bool ?? false
        let face: NoticeFace? = (object["face"] as? [String: Any]).flatMap { face in
            guard let name = text(face["name"]) else { return nil }
            return NoticeFace(name: name, id: nonEmpty(text(face["id"])), picture: text(face["picture"]), provider: text(face["provider"]))
        }
        let chips: [NoticeChip] = (object["chips"] as? [Any] ?? []).compactMap { item in
            guard let chip = item as? [String: Any], let label = text(chip["text"]) else { return nil }
            return NoticeChip(text: label, tone: text(chip["tone"]))
        }
        let actions: [NoticeAction] = (object["actions"] as? [Any] ?? []).compactMap { item in
            guard let action = item as? [String: Any], let label = text(action["label"]) else { return nil }
            let ask = (action["input"] as? [String: Any]).map { NoticeAsk(placeholder: text($0["placeholder"]), button: text($0["button"])) }
            return NoticeAction(id: text(action["id"]) ?? label, label: label, icon: text(action["icon"]), danger: action["danger"] as? Bool,
                                input: ask, dismisses: action["dismisses"] as? Bool, press: action["press"] as? Bool)
        }
        var record = NoticeRecord(
            id: id,
            key: nonEmpty(text(object["key"])),
            group: nonEmpty(text(object["group"])),
            kind: text(object["kind"]) ?? "info",
            title: text(object["title"]) ?? "",
            detail: text(object["detail"]),
            face: face,
            chips: chips,
            progress: progress,
            running: running,
            working: object["working"] as? Bool,
            actions: actions,
            at: number(object["at"]) ?? now,
            read: (object["read"] as? Bool) ?? quiet,
            quiet: quiet,
            about: nonEmpty(text(object["about"])),
            count: number(object["count"]).map { max(1, Int($0.rounded(.down))) },
            since: number(object["since"])
        )
        record.expandedText = object["expandedText"] as? String
        return record
    }

    /// The held record with the fields `object` gives. A field it leaves out keeps its value.
    /// By id, the update is the web's `{...stored, ...input}`: the read state is the one given, else kept.
    /// By key, it is the web's live update: a finish (running work no longer running) clears its progress, a change of
    /// state or kind is news (unread), and what the input says about `read` is not used.
    static func merged(_ held: NoticeRecord, with object: [String: Any], now: Double, byKey: Bool) -> NoticeRecord? {
        var fields = dictionary(of: held)
        for (name, value) in object where !(byKey && name == "read") { fields[name] = value }
        fields["id"] = held.id
        if byKey {
            let givesState = object["running"] != nil || object["progress"] != nil
            let runningNow = givesState ? (parse(object, now: now)?.running ?? false) : held.running
            let finished = held.running && !runningNow
            let kindChanged = (object["kind"] as? String).map { $0 != held.kind } ?? false
            if finished {
                fields["progress"] = NSNull()
                fields["running"] = false
            }
            fields["read"] = held.read && !(finished || kindChanged)
        }
        guard var next = parse(fields, now: now) else { return nil }
        if held.running, !next.running, number(object["at"]) == nil { next.at = now }
        return next
    }

    /// The record as a JSON-like object, the same shape `parse` reads.
    private static func dictionary(of record: NoticeRecord) -> [String: Any] {
        let data = (try? JSONEncoder().encode(record)) ?? Data("{}".utf8)
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    }

    private static func text(_ value: Any?) -> String? { value as? String }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        return value
    }

    /// A JSON number. A JSON true or false is not a number here, though NSNumber bridges 1 and 0 to Bool.
    private static func number(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let double = number.doubleValue
        return double.isFinite ? double : nil
    }

    private static func progressOf(_ value: Any?) -> NoticeProgress? {
        guard let object = value as? [String: Any] else { return nil }
        let amount = number(object["value"]).map { min(1, max(0, $0)) }
        return NoticeProgress(value: amount, label: text(object["label"]))
    }
}
