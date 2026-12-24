import AppKit
import SwiftUI
import Testing
@testable import XdiveApp
@testable import XdiveClient
import XdiveCore

@Test func theRowsOfAListKnowTheirPlaces() {
    let before = RowPlaces([(id: "a", length: 100), (id: "b", length: 50), (id: "c", length: 80), (id: "d", length: 100)], spacing: 6)
    #expect(before.starts == [0, 106, 162, 248] && before.length == 348)
    #expect(before.rows(in: 101 ... 105).isEmpty)
    #expect(before.rows(in: 90 ... 170) == 0 ..< 3)
    #expect(before.rows(in: 900 ... 1000).isEmpty)

    // A row before the ones in view leaves: scroll back by as much as it took.
    let without = RowPlaces([(id: "b", length: 50), (id: "c", length: 80), (id: "d", length: 100)], spacing: 6)
    #expect(before.shift(to: without, at: 106) == -106)
    // A row before grows, and one in view does: only the one before moves what is seen.
    let grown = RowPlaces([(id: "a", length: 130), (id: "b", length: 90), (id: "c", length: 80), (id: "d", length: 100)], spacing: 6)
    #expect(before.shift(to: grown, at: 100) == 30)
    // A list at its start stays at its start, and one whose rows in view are all gone holds to what is left.
    #expect(before.shift(to: without, at: 0) == 0)
    let ended = RowPlaces([(id: "a", length: 100), (id: "b", length: 50), (id: "c", length: 80)], spacing: 6)
    #expect(before.shift(to: ended, at: 248) == 0)
    #expect(before.shift(to: RowPlaces([]), at: 248) == 0)
}

@MainActor
@Test func noCardOpensForATileThatOnlyPassesUnderThePointer() {
    let memory = ListMemory()
    var told: [String] = []
    let tell: (ActorSeen, String, Bool, CGRect?) -> Void = { actor, _, inside, _ in told.append("\(actor.id) \(inside)") }
    func pointer(_ inside: Bool, _ id: String) {
        let actor = ActorSeen(id: id, name: id, voice: nil, working_on: nil, speaking: false)
        memory.pointer(inside, on: actor, face: id, at: ActorHoverAnchorBox(), tell: tell)
    }
    pointer(true, "a")
    memory.scrolling(true)
    pointer(false, "a")
    pointer(true, "b")
    pointer(false, "b")
    pointer(true, "c")
    #expect(told == ["a true"])
    memory.scrolling(false)
    #expect(told == ["a true", "c true"], "the tile the pointer ends on gets its card")
}

/// A tile is as wide as the list says, so a width that is too small would cut its words off.
@MainActor
@Test func aLineIsMeasuredAsSwiftUILaysItOut() {
    _ = NSApplication.shared
    let lines = ["Ada", "Claude Code", "Write the launch email for the spring release", "↳ Fix the \u{201C}login\u{201D} page: now",
                 "Why the build is slow on Tuesdays", "Moss 12", "日本語のタイトル", "🚀 Ship it", "WWWW iiii", "Tidy the tests"]
    let fonts: [(CGFloat, NSFont.Weight, Font.Weight)] = [(11.5, .medium, .medium), (11.5, .semibold, .semibold), (10, .regular, .regular)]
    var short: CGFloat = 0, long: CGFloat = 0
    for line in lines {
        for (size, weight, drawn) in fonts {
            let natural = NSHostingView(rootView: Text(line).font(.system(size: size, weight: drawn)).lineLimit(1).fixedSize()).fittingSize.width
            let measured = TextWidth.of(line, size: size, weight: weight)
            short = max(short, natural - measured)
            long = max(long, measured - natural)
        }
    }
    print("MEASURED text widths: at most \(short) pt too narrow and \(long) pt too wide")
    #expect(short <= 0.01 && long <= 1)
}
