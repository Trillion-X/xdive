// tools/screen-look/do-work/swift/Sources/ScreenLookMacChrome/Notices/NoticeKinds.swift
//
// PURPOSE
//   What each kind of notice looks like and where it sits, read from the same notification-kinds.json the web center
//   reads. A kind's Lucide icon name becomes an SF Symbol through the rows file notice-symbols.json; an icon with no row
//   there draws the file's fallback symbol. An app ships both files (`bundled`). A new kind is one row and no code here.
//
// NON-NEGOTIABLE INVARIANTS
//   1. No kind name appears in this file. Kind -> symbol, tone and place are DATA.
//   2. An unknown kind, icon or field is never an error: it draws with the fallback, and a malformed row is skipped.
//   3. Pure Foundation: no UI, no clock, no file system beyond those two files.

import Foundation

/// How one kind is drawn and where it is counted.
public struct NoticeLook: Equatable, Sendable {
    /// An SF Symbol name.
    public let symbol: String
    /// The glance tone word: info, good, bad, attention or quiet.
    public let tone: String
    /// The kind's own tone word from notification-kinds.json (blue, purple, green, yellow, red, neutral): the colour it draws in.
    public let rawTone: String
    /// `"place": "quiet"`: background kind that never raises the unread count.
    public let quiet: Bool
    /// Its raw tone is red or yellow: the Problems filter.
    public let problem: Bool
    /// `"place_name": "Servers"`: the Servers filter.
    public let server: Bool
    /// `"needs": true`: the kind asks the person for something. Such a row comes before the other rows of its day.
    public let needs: Bool
    /// `"doing": "working"`: what the one on the row does now, a state word of the face rows. Nil: nothing to show.
    public let doing: String?
}

public struct NoticeKinds: Sendable {
    /// Words shown for a notice with no title (the same empty title the web center keeps).
    public static let untitled = "Notification"

    private struct Row: Sendable {
        let icon: String?
        let tone: String?
        let place: String?
        let placeName: String?
        let needs: Bool
        let doing: String?
    }

    /// What each state of an AI is called (working: Working), as the web center says it.
    public let stateWords: [String: String]
    private let rows: [String: Row]
    private let fallbackIcon: String
    private let fallbackTone: String
    private let listingTones: [String: String]
    private let symbols: [String: String]
    private let fallbackSymbol: String

    /// Builds the kinds from the two files' bytes. Throws only when a file is not a JSON object at all.
    public init(kindsJSON: Data, symbolsJSON: Data) throws {
        guard let kinds = try JSONSerialization.jsonObject(with: kindsJSON) as? [String: Any] else {
            throw NoticeKindsError.notAnObject("notification-kinds.json")
        }
        let symbolsFile = (try? JSONSerialization.jsonObject(with: symbolsJSON)) as? [String: Any] ?? [:]

        var table: [String: Row] = [:]
        for (name, value) in (kinds["kinds"] as? [String: Any] ?? [:]) {
            guard let row = value as? [String: Any] else { continue }
            table[Self.key(name)] = Row(icon: row["icon"] as? String, tone: row["tone"] as? String,
                                        place: row["place"] as? String, placeName: row["place_name"] as? String,
                                        needs: row["needs"] as? Bool ?? false, doing: row["doing"] as? String)
        }
        rows = table
        stateWords = (kinds["words"] as? [String: Any])?["ai_states"] as? [String: String] ?? [:]
        let fallback = kinds["fallback"] as? [String: Any] ?? [:]
        fallbackIcon = fallback["icon"] as? String ?? "Bell"
        fallbackTone = fallback["tone"] as? String ?? "neutral"
        listingTones = Dictionary((kinds["listing_tones"] as? [String: String] ?? [:]).map { (Self.key($0.key), $0.value) },
                                  uniquingKeysWith: { first, _ in first })

        var symbolTable: [String: String] = [:]
        for (icon, symbol) in (symbolsFile["symbols"] as? [String: String] ?? [:]) { symbolTable[Self.key(icon)] = symbol }
        symbols = symbolTable
        fallbackSymbol = symbolsFile["fallback"] as? String ?? "bell"
    }

    /// Reads both files from the URLs the app gives.
    public static func load(kindsURL: URL, symbolsURL: URL) throws -> NoticeKinds {
        try NoticeKinds(kindsJSON: Data(contentsOf: kindsURL), symbolsJSON: Data(contentsOf: symbolsURL))
    }

    /// The two files the app brought along. One that is missing or cannot be read gives every kind the fallback look.
    public static func bundled() -> NoticeKinds {
        let empty = Data("{}".utf8)
        let read = { (name: String) in MacLook.bundledFile(name).flatMap { try? Data(contentsOf: $0) } ?? empty }
        // The empty object is a valid kinds file, so the second one cannot fail.
        return (try? NoticeKinds(kindsJSON: read("notification-kinds.json"), symbolsJSON: read("notice-symbols.json")))
            ?? (try! NoticeKinds(kindsJSON: empty, symbolsJSON: empty))
    }

    /// How a kind is drawn and counted. A kind with no row draws with the fallback.
    public func look(for kind: String) -> NoticeLook {
        let row = rows[Self.key(kind)]
        let rawTone = row?.tone ?? fallbackTone
        return NoticeLook(
            symbol: symbol(forIcon: row?.icon ?? fallbackIcon),
            tone: listingTones[Self.key(rawTone)] ?? listingTones[Self.key(fallbackTone)] ?? "quiet",
            rawTone: rawTone,
            quiet: row?.place == "quiet",
            problem: rawTone == "red" || rawTone == "yellow",
            server: row?.placeName.map { Self.key($0) == "servers" } ?? false,
            needs: row?.needs ?? false,
            doing: row?.doing
        )
    }

    /// The SF Symbol for a Lucide icon name (either casing), else the fallback symbol.
    public func symbol(forIcon icon: String) -> String {
        symbols[Self.key(icon)] ?? fallbackSymbol
    }

    /// The SF Symbol for an action's icon name. Nil when there is no row: the button then shows its words alone.
    public func actionSymbol(forIcon icon: String) -> String? { symbols[Self.key(icon)] }

    /// Lucide names compare without case, dashes, underscores or spaces: "CircleCheck", "circle-check" and "circle_check" are one icon.
    static func key(_ name: String) -> String {
        name.lowercased().filter { $0.isLetter || $0.isNumber }
    }
}

public enum NoticeKindsError: Error, Equatable {
    case notAnObject(String)
}
