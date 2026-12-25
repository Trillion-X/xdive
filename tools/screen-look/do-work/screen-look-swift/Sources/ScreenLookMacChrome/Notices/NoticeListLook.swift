// tools/screen-look/do-work/swift/Sources/ScreenLookMacChrome/Notices/NoticeListLook.swift
//
// PURPOSE
//   Every size and colour the notice list draws, read from its look rows (tools/screen-look/read-data/mac-look/notices.json)
//   through MacLook, the same way every shared part reads its rows (Parts/README.md). Colours are palette keys, or
//   `key@opacity`, resolved by MacLook.
//
// NON-NEGOTIABLE INVARIANTS
//   1. No number or colour for the list is written in a view: each comes from a row here.
//   2. A rows file that does not fit is named by MacLook.check at app start, with its key, path and reason.

import Foundation
import SwiftUI

public struct NoticeTextLook: Codable, Sendable, Equatable {
    public var size: Double
    /// "regular", "medium" or "semibold".
    public var weight: String

    public var font: Font {
        .system(size: size, weight: Self.weightOf(weight))
    }

    static func weightOf(_ name: String) -> Font.Weight {
        switch name {
        case "medium": return .medium
        case "semibold": return .semibold
        default: return .regular
        }
    }
}

/// A tone's tile fill and symbol ink.
public struct NoticeToneLook: Codable, Sendable, Equatable {
    public var fill: LookColour
    public var ink: LookColour
}

public struct NoticeListLook: LookRows {
    public static var key: String { "notices" }

    /// The face or the icon tile at the left. The faces and tiles have rows of their own (`face`, `badge`).
    public struct Tile: Codable, Sendable, Equatable {
        public var size: Double
        /// The badge tone each kind colour word draws its icon tile in.
        public var tones: [String: String]
        public var otherTone: String
    }

    /// How a row that was read steps back.
    public struct Read: Codable, Sendable, Equatable {
        public var ink: LookColour
        public var weight: String
        public var tileOpacity: Double
    }

    public struct RowSpacing: Codable, Sendable, Equatable {
        public var padding: Double
        public var gap: Double
        /// How far the singles under an open group are pushed in.
        public var indent: Double
        public var radius: Double
        public var lineGap: Double
        public var sectionGap: Double
    }

    public struct Colours: Codable, Sendable, Equatable {
        public var ink: LookColour
        public var inkSecondary: LookColour
        public var inkTertiary: LookColour
        public var surface: LookColour
        public var hairline: LookColour
        public var badge: NoticeToneLook
        public var tones: [String: NoticeToneLook]
    }

    public var title: NoticeTextLook
    public var detail: NoticeTextLook
    public var time: NoticeTextLook
    public var count: NoticeTextLook
    public var section: NoticeTextLook
    public var header: NoticeTextLook
    /// The word for what somebody does now, beside their name.
    public var state: NoticeTextLook
    public var empty: NoticeTextLook
    public var bell: NoticeTextLook
    public var badge: NoticeTextLook
    public var tile: Tile
    public var read: Read
    public var row: RowSpacing
    public var colours: Colours

    /// The tint of a kind colour word (blue, purple, green, yellow, red, neutral); an unknown word draws neutral.
    public func tone(_ name: String) -> NoticeToneLook {
        colours.tones[name] ?? colours.tones["neutral"] ?? NoticeToneLook(fill: LookColour(both: "ink@0.10"), ink: LookColour(both: "ink_2"))
    }
}
