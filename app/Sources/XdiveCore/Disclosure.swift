import Foundation

/// What xdive tells people about where their data goes. Pure, so the wording is tested and the same in the first minute, in the question
/// outside it and in Settings. What xdive itself sends, and to whom, the service says (`goes_to`): it knows what is picked.
public enum Disclosure {
    /// What goes somewhere, and to whom ("words": "Anthropic"). Empty: it all stays on this Mac.
    public typealias GoesTo = [String: String]

    /// What an AI can see, and what xdive itself sends.
    public static func text(capture: CaptureMode, targetApp: String?, goesTo: GoesTo) -> String {
        let sees = switch capture {
        case .screen: "An AI sees your screen only when it looks, and what it sees goes to the company behind it."
        case .app: targetApp.map { "An AI sees only \($0), and only when it looks. What it sees goes to the company behind it." } ?? "Pick the app that AIs may see."
        }
        let sent = Sent.allCases.compactMap { kind in goesTo[kind.rawValue].map(kind.line) }
        return ([sees] + sent).joined(separator: " ")
    }

    /// What xdive itself can send to somebody, by the names the service has for it.
    public enum Sent: String, CaseIterable, Sendable {
        case words, pictures, speech, voice

        public func line(to company: String) -> String {
            switch self {
            case .words: "What you say to xdive goes to \(company) as text, with your notes for the app you're using."
            case .pictures: "Pictures of your screen go to \(company) when an AI has xdive check something."
            case .speech: "What xdive says goes to \(company) as text, for its voice."
            case .voice: "What you say goes to \(company) as sound."
            }
        }
    }

    /// "OpenAI", "OpenAI and Google", "OpenRouter, Google and OpenAI".
    public static func list(_ names: [String]) -> String {
        guard let last = names.last, names.count > 1 else { return names.first ?? "" }
        return names.dropLast().joined(separator: ", ") + " and " + last
    }

    /// What the user agreed to: the set of companies named in the disclosure
    /// they accepted (nil before the first acceptance). Turning Live on or
    /// switching the model can add a company; nothing goes to it until the
    /// user accepts a disclosure that names it.
    public struct Consent: Equatable, Sendable {
        public private(set) var accepted: Set<String>?

        public init(accepted: Set<String>? = nil) { self.accepted = accepted }

        /// Companies in `recipients` not accepted yet (all of them before the
        /// first acceptance), in the order given.
        public func unaccepted(_ recipients: [String]) -> [String] {
            recipients.filter { !(accepted ?? []).contains($0) }
        }

        /// True when the disclosure was accepted once and covers everyone in
        /// `recipients`. An empty list (everything stays on this Mac) still
        /// needs the first acceptance.
        public func covers(_ recipients: [String]) -> Bool {
            accepted != nil && unaccepted(recipients).isEmpty
        }

        /// "Allow": the accepted set grows to include `recipients`.
        public mutating func accept(_ recipients: [String]) {
            accepted = (accepted ?? []).union(recipients)
        }

        /// The stored form (sorted names), nil before the first acceptance.
        public var stored: [String]? { accepted.map { $0.sorted() } }

        /// From UserDefaults. `legacyAccepted` is the old plain flag, from before the set existed.
        public static func load(stored: [String]?, legacyAccepted: Bool) -> Consent {
            Consent(accepted: stored.map(Set.init) ?? (legacyAccepted ? [] : nil))
        }
    }

    /// The extra line when the disclosure is shown again: who is new.
    public static func newRecipientsLine(_ new: [String]) -> String? {
        new.isEmpty ? nil : "New since you last agreed: \(list(new))."
    }
}
