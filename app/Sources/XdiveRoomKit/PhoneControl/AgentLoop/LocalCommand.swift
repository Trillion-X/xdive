import Foundation

/// An utterance the loop acts on itself, at once, without asking the model.
///
/// A command is recognised only when it is the whole utterance after normalising: case and
/// punctuation are ignored, filler words ("please", "ok", "okay", "now", "just", "um", "uh",
/// "hey") are dropped and an immediately repeated word counts once, so "Stop!", "please stop" and
/// "stop stop stop" all stop. A longer or multi-step instruction, such as "stop the timer",
/// "scroll down and tap Save", or "open Safari and search flights", goes to the model.
///
/// "Go back" is deliberately absent: iOS has no universal back, so the model handles it.
public enum LocalCommand: Equatable, Sendable {
    /// Halt the current task and any countdown.
    case stop
    /// Press Home.
    case home
    /// Reveal content further down the page.
    case scrollDown
    /// Reveal content further up the page.
    case scrollUp
    /// Open an app directly by name without calling a vision model.
    case openApp(String)

    public init?(utterance: String) {
        let tokens = Self.tokens(utterance)
        guard !tokens.isEmpty else { return nil }
        let normalised = tokens.map(\.lower).joined(separator: " ")

        switch normalised {
        case "stop", "stop it", "cancel", "cancel it", "cancel that", "never mind", "nevermind":
            self = .stop
            return
        case "home", "go home":
            self = .home
            return
        case "scroll down":
            self = .scrollDown
            return
        case "scroll up":
            self = .scrollUp
            return
        default:
            break
        }

        if let app = Self.parseOpenApp(tokens: tokens) {
            self = .openApp(app)
            return
        }

        return nil
    }

    private struct Token {
        let original: String
        let lower: String
    }

    private static let filler: Set<String> = ["please", "ok", "okay", "now", "just", "um", "uh", "hey"]

    private static let multiStepGuards: Set<String> = [
        "and", "then", "to", "for", "search", "type", "tap", "click",
        "message", "text", "send", "play", "call", "find", "look",
        "go", "book", "order",
    ]

    /// Lower-case words joined by single spaces, without punctuation, filler or stutters.
    static func normalised(_ utterance: String) -> String {
        tokens(utterance).map(\.lower).joined(separator: " ")
    }

    private static func tokens(_ utterance: String) -> [Token] {
        var result: [Token] = []
        let cleaned = utterance
            .replacingOccurrences(of: "'", with: "")
            .replacingOccurrences(of: "\u{2019}", with: "")
        let rawWords = cleaned.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        for raw in rawWords {
            let original = String(raw)
            let lower = original.lowercased()
            guard !filler.contains(lower), lower != result.last?.lower else { continue }
            result.append(Token(original: original, lower: lower))
        }
        return result
    }

    /// Recognises simple single-intent "open <app>" / "launch <app>" utterances.
    /// Returns nil for any multi-step utterance or anything longer than 3 app-name words.
    private static func parseOpenApp(tokens: [Token]) -> String? {
        guard let verb = tokens.first?.lower, verb == "open" || verb == "launch" else {
            return nil
        }
        var slice = Array(tokens.dropFirst())
        guard !slice.isEmpty else { return nil }

        // Reject multi-step intents before trimming suffixes so phrases like
        // "open Safari to search on my phone" still defer to the full model loop.
        if slice.contains(where: { multiStepGuards.contains($0.lower) }) {
            return nil
        }

        if let first = slice.first?.lower, first == "my" || first == "the" {
            slice.removeFirst()
        }

        // Strip optional trailing "on my phone", "on this phone", or "app".
        var changed = true
        while changed && !slice.isEmpty {
            changed = false
            if slice.count >= 3 {
                let tail3 = slice.suffix(3).map(\.lower)
                if tail3 == ["on", "my", "phone"] || tail3 == ["on", "this", "phone"] {
                    slice.removeLast(3)
                    changed = true
                    continue
                }
            }
            if slice.last?.lower == "app" {
                slice.removeLast()
                changed = true
            }
        }

        guard !slice.isEmpty, slice.count <= 3 else { return nil }
        guard !slice.contains(where: { multiStepGuards.contains($0.lower) }) else { return nil }

        let formatted = slice.map { token -> String in
            if token.original.contains(where: \.isUppercase) {
                return token.original
            }
            guard let first = token.original.first else { return token.original }
            return String(first).uppercased() + token.original.dropFirst()
        }
        return formatted.joined(separator: " ")
    }
}
