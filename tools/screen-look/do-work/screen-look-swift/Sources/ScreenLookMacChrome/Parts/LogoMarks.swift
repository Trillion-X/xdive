// tools/screen-look/do-work/swift/Sources/ScreenLookMacChrome/Parts/LogoMarks.swift
//
// PURPOSE
//   The real logos of the programs, AIs and places a row can come from, by any name they go by. The logos are one file of
//   rows the app ships (made by tools/ui/show/provider-mark/marks-for-an-app.mjs); each is drawn from its vector once.
//
// NON-NEGOTIABLE INVARIANTS
//   1. No company is named here: a new logo is a row.
//   2. A name nobody has a logo for gives nil: a face then stands without one, and a place keeps its letters on its colour.

import AppKit
import SwiftUI

/// One logo. `oneColour`: it is a single shape that takes the ink it is drawn on.
public struct LogoMark {
    public let image: Image
    public let oneColour: Bool

    public init(image: Image, oneColour: Bool) {
        self.image = image
        self.oneColour = oneColour
    }
}

@MainActor
public final class LogoMarks {
    /// The app's logos. Empty until the app reads its file.
    public static var current = LogoMarks()

    private struct File: Decodable {
        struct Mark: Decodable {
            let svg: String
            let one_colour: Bool
        }
        let names: [String: String]
        let marks: [String: Mark]
    }

    private let names: [String: String]
    private let marks: [String: File.Mark]
    private var drawn: [String: LogoMark] = [:]

    public init() {
        names = [:]
        marks = [:]
    }

    /// Reads the file `marks-for-an-app.mjs` made. Throws when it is not that file.
    public init(json: Data) throws {
        let file = try JSONDecoder().decode(File.self, from: json)
        names = file.names
        marks = file.marks
    }

    /// The logo of a name (a provider, a program, a place), written in any case and with spaces, dashes or neither.
    public func mark(for name: String?) -> LogoMark? {
        guard let name else { return nil }
        let plain = Self.plain(name)
        let id = names[plain] ?? plain
        if let ready = drawn[id] { return ready }
        guard let row = marks[id], let picture = NSImage(data: Data(row.svg.utf8)), picture.isValid else { return nil }
        let mark = LogoMark(image: Image(nsImage: picture), oneColour: row.one_colour)
        drawn[id] = mark
        return mark
    }

    nonisolated static func plain(_ name: String) -> String {
        String(name.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
    }
}

/// A place or a program as its real logo on a glossy paper tile, as an app's icon. One nobody has a logo for keeps its
/// letters on its own colour. How it goes there now is a dot cut into the lower right corner. Its rows are `face.place`.
public struct PlaceMark: View {
    private let mark: LogoMark?
    public var id: String?
    public var letters: String
    public var colourHex: String?
    public var size: CGFloat
    /// The colour of how it goes there now (live, waiting, stopped). Nil: no dot.
    public var state: Color?
    /// What a screen reader says. Nil: decoration beside its written name.
    public var name: String?

    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme

    public init(id: String?, letters: String = "", colourHex: String? = nil, size: CGFloat = 20, state: Color? = nil, name: String? = nil) {
        mark = nil
        self.id = id
        self.letters = letters
        self.colourHex = colourHex
        self.size = size
        self.state = state
        self.name = name
    }

    /// A logo the caller has already found.
    public init(_ mark: LogoMark, size: CGFloat = 20) {
        self.mark = mark
        letters = ""
        self.size = size
    }

    public var body: some View {
        let rows = look.rows(FaceTileLook.self)
        if let state {
            let dot = max(CGFloat(rows.place.dotMinimum), size * CGFloat(rows.place.dot))
            let hang = size * CGFloat(rows.place.offset)
            tile(rows)
                .mask { CornerCut(centre: size + hang - dot / 2, radius: dot / 2 + CGFloat(rows.place.cut)).fill(style: FillStyle(eoFill: true)) }
                .overlay(alignment: .bottomTrailing) {
                    Circle().fill(state).frame(width: dot, height: dot).offset(x: hang, y: hang)
                }
        } else {
            tile(rows)
        }
    }

    private func tile(_ rows: FaceTileLook) -> BadgeIcon {
        guard let mark = mark ?? LogoMarks.current.mark(for: id) else {
            return BadgeIcon(.letters(letters), fill: .hex(colourHex ?? ""), size: size, name: name)
        }
        let side = size * CGFloat(rows.place.fills)
        return BadgeIcon(.picture(AnyView(
            mark.image
                .resizable()
                .renderingMode(mark.oneColour ? .template : .original)
                .scaledToFit()
                .foregroundStyle(look.colour(rows.logo.ink, scheme: scheme))
                .frame(width: side, height: side)
        )), fill: .tone("paper"), size: size, name: name)
    }
}
