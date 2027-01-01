import Foundation

/// What the companion says when something goes wrong, in two sizes: a plain
/// line that fits the 40-character overlay label, and the full reason for the
/// answer card. Pure, so every message is testable without a window.
public struct CompanionNotice: Equatable, Sendable {
    /// The overlay label's limit, in characters.
    public static let limit = 40

    /// At most `limit` characters, plain words, never cut mid-word.
    public let short: String
    /// Everything we know, for the answer card.
    public let full: String

    public init(short: String, full: String) {
        self.short = Self.fit(short)
        self.full = full
    }

    /// `text` on one line within `limit` characters: whole words, then "…".
    public static func fit(_ text: String, limit: Int = limit) -> String {
        let one = text.split(whereSeparator: \.isNewline).joined(separator: " ")
            .split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
        guard one.count > limit else { return one }
        var out = ""
        for word in one.split(separator: " ") {
            let next = out.isEmpty ? String(word) : out + " " + word
            if next.count > limit - 1 { break }
            out = next
        }
        if out.isEmpty { out = String(one.prefix(limit - 1)) }  // one long word
        while let last = out.last, ",;:-".contains(last) { out.removeLast() }
        return out + "…"
    }

    // MARK: - Errors from the brain (`error` events)

    /// A plain line for an `error` event. Short messages pass as they are;
    /// long ones get a plain summary by code, and the card keeps the message.
    public static func error(code: String, message: String) -> CompanionNotice {
        let msg = message.trimmingCharacters(in: .whitespacesAndNewlines)
        if code == "voice" { return CompanionNotice(short: "You can't hear me right now", full: msg) }
        if msg.count <= limit, !msg.isEmpty { return CompanionNotice(short: msg, full: withNextStep(msg, code: code)) }
        let lower = msg.lowercased()
        let short: String
        switch code {
        case "timeout":
            short = "Took too long, so I stopped"
        case "stuck":
            short = "Stuck on the same step, so I stopped"
        case "max_turns":
            short = "Ran out of steps before finishing"
        case "unverified":
            short = "Done, but I could not confirm it"
        case "instant":
            short = "That command did not run"
        case "insert":
            short = "Insert did not run"
        case "agent_acting":
            short = "Another agent is acting"
        case "acting_lock":
            short = "Cannot create the acting lock"
        case "audio", "audio_busy", "audio_empty":
            short = "I could not hear that"
        case "capture_start":
            short = "Screen capture stopped"
        case "nobody_checks":
            short = "I can't check what your AIs do"
        default:
            short = modelProblem(lower)?.short ?? "That did not work"
        }
        return CompanionNotice(short: short, full: withNextStep(msg.isEmpty ? short : msg, code: code))
    }

    /// Keep a provider's rejection out of the roster without changing a person's name or the delivery address.
    public static func displayLine(_ text: String) -> String {
        guard text.contains("429"),
              text.range(of: #"\b(request rejected|HTTP(?:/\d(?:\.\d)?)?|status(?: code)?|error)\D{0,12}429\b|^\s*429\b.*(?:rate.limit|too many requests)"#, options: [.regularExpression, .caseInsensitive]) != nil
        else { return text }
        return "Too many requests. Try again later."
    }

    /// The next step for each model failure, in the words the brain uses
    /// (providers/base.py `next_step`).
    static let keyStep = "Paste the key again in Settings, \"Who answers you, and AI keys\"."
    static let quotaStep = "Wait a minute or pick another model."
    static let slowStep = "Try again, or pick a faster model."
    static let networkStep = "Check your connection or proxy, then try again."

    static func modelProblem(_ lower: String) -> (short: String, step: String)? {
        if lower.contains("401") || lower.contains("403") || lower.contains("api key") || lower.contains("unauthorized") {
            return ("The model refused the key", keyStep)
        } else if lower.contains("429") || lower.contains("quota") || lower.contains("rate limit") {
            return ("The model is busy or out of quota", quotaStep)
        } else if lower.contains("timed out") || lower.contains("took longer") || lower.contains("timeout") {
            return ("The model took too long", slowStep)
        } else if lower.contains("connect") || lower.contains("network") || lower.contains("offline") {
            return ("Could not reach the model", networkStep)
        }
        return nil
    }

    /// The card says what to do next for a model failure, unless the brain
    /// already did (it leads its message with the step).
    static func withNextStep(_ full: String, code: String) -> String {
        let named = ["timeout", "stuck", "max_turns", "unverified", "instant", "insert", "agent_acting", "acting_lock",
                     "audio", "audio_busy", "audio_empty", "capture_start"]
        guard !named.contains(code), let step = modelProblem(full.lowercased())?.step else { return full }
        let known = [keyStep, quotaStep, slowStep, networkStep, "Re-enter the key", "Wait a minute",
                     "Try again in a minute", "Check your connection"]
        if known.contains(where: { full.contains($0) }) { return full }
        return full + (full.hasSuffix(".") ? " " : ". ") + step
    }

    // MARK: - The connection to the brain

    /// Lost the connection; xdive is trying again by itself.
    public static func reconnecting(reason: String, attempt: Int, of total: Int) -> CompanionNotice {
        let why = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        return CompanionNotice(
            short: "Lost the connection. Trying again",
            full: "xdive lost its connection" + (why.isEmpty ? "" : " (\(why))")
                + ". It is reconnecting by itself (try \(attempt) of \(total)). Nothing runs until it is back.")
    }

    /// Back after a lost connection.
    public static let reconnected = CompanionNotice(
        short: "Back online",
        full: "xdive is connected again. A task that was running when the connection dropped was stopped; ask again to run it.")

    /// Every try failed: the user decides what next.
    public static func gaveUp(reason: String, tries: Int) -> CompanionNotice {
        let why = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        return CompanionNotice(
            short: "xdive can't connect",
            full: "xdive could not connect after \(tries) tries" + (why.isEmpty ? "" : " (\(why))")
                + ". Look at \(BrainLaunch.advanced), or ask again to try once more.")
    }

    // MARK: - The yes

    /// They said "Later" when xdive asked whether AIs may see the screen.
    public static let nothingSent = CompanionNotice(
        short: "Nothing was sent",
        full: "You said later, so nothing was sent. Try again whenever you like.")
}

/// When to try the brain again after the connection drops: a few quick tries
/// that back off, then stop and say so. Pure, so the schedule is testable.
public struct ReconnectPolicy: Equatable, Sendable {
    public let delays: [Double]

    public init(delays: [Double] = [0.5, 1, 2, 4, 8]) { self.delays = delays }

    public var tries: Int { delays.count }

    /// Seconds before try `attempt` (1-based), or nil when every try is used.
    public func delay(before attempt: Int) -> Double? {
        attempt >= 1 && attempt <= delays.count ? delays[attempt - 1] : nil
    }
}
