import Foundation
import XdiveCore

/// Where the film is. It goes by a clock that is handed to it, so every way through it can be tried without a screen: it plays, waits
/// for the person, goes on after their click, and jumps to where it waits when they have seen enough.
struct ShowClock: Equatable {
    enum Part: Equatable { case plays, waits, goesOn, isOver }

    /// How long it takes to go dark and come back when somebody skips.
    static let dark = 0.24, light = 0.5

    let holds, ends: Double
    /// The clock at the film's first moment, at their skip and at their click.
    private(set) var began: Double
    private(set) var skipped: Double?
    private(set) var clicked: Double?

    init(_ show: Show, began: Double) { (holds, ends, self.began) = (show.holds, show.ends, began) }

    func part(at now: Double) -> Part {
        if let clicked { return holds + now - clicked >= ends ? .isOver : .goesOn }
        return time(at: now) >= holds ? .waits : .plays
    }

    /// The moment of the film to be shown.
    func time(at now: Double) -> Double {
        if let clicked { return min(holds + max(now - clicked, 0), ends) }
        if let skipped, now >= skipped + Self.dark { return holds }
        return min(max(now - began, 0), holds)
    }

    /// Seconds since it began, which go on while it waits: everybody breathes.
    func alive(at now: Double) -> Double { max(now - began, 0) }

    /// How long it has waited for them. Nothing while it plays, and nothing from their click on.
    func waited(at now: Double) -> Double? {
        guard part(at: now) == .waits else { return nil }
        return now - (skipped.map { min($0 + Self.dark, began + holds) } ?? began + holds)
    }

    /// Its first moment is known now. Before that it stands at the first picture, and a skip counts already.
    mutating func begin(at now: Double) { began = now }

    /// How much of the picture is gone for a moment, 0 to 1, because they skipped.
    func veil(at now: Double) -> Double {
        guard let skipped else { return 0 }
        let since = now - skipped
        return since < Self.dark ? max(since / Self.dark, 0) : max(1 - (since - Self.dark) / Self.light, 0)
    }

    /// A click, Return, Space or Esc. True: it changed something. What they press while it goes dark is still the same wish.
    mutating func press(at now: Double) -> Bool {
        switch part(at: now) {
        case .plays where skipped == nil: skipped = now
        case .waits where skipped.map({ now > $0 + Self.dark + Self.light }) ?? true: clicked = now
        default: return false
        }
        return true
    }
}
