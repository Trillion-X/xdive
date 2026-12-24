// ScreenLookMacChrome/SoundRules.swift
//
// A rule says when a sound may play. Its condition is a plain-string predicate over what the app says is open on
// screen (for example "chat expanded", "menu open", "do not disturb"). `!` negates, `&&` and `||` combine, and a
// name that the app did not report as open is false. Pure: no screen, no clock.

import Foundation

/// One rule from the catalog (`context_play_rules`): an id, its words, and the plain predicate.
public struct SoundRule: Equatable, Sendable {
    public var id: String
    public var label: String
    public var description: String
    public var predicate: String

    public init(id: String, label: String, description: String = "", predicate: String) {
        self.id = id
        self.label = label
        self.description = description
        self.predicate = predicate
    }
}

public enum SoundOpenStates {
    /// True when the predicate holds for the states the app reports as open. Empty predicates are false.
    public static func holds(_ predicate: String, open: Set<String>) -> Bool {
        let trimmed = predicate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let openNames = Set(open.map(normalized))
        for branch in trimmed.components(separatedBy: "||") {
            let allTrue = branch.components(separatedBy: "&&").allSatisfy { atomHolds($0, openNames: openNames) }
            if allTrue { return true }
        }
        return false
    }

    private static func atomHolds(_ raw: String, openNames: Set<String>) -> Bool {
        var token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while token.hasPrefix("("), token.hasSuffix(")"), token.count >= 2 {
            token = String(token.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var negated = false
        while token.hasPrefix("!") {
            negated.toggle()
            token = String(token.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let name = normalized(token)
        let base: Bool
        switch name {
        case "true", "1": base = true
        case "false", "0": base = false
        default: base = openNames.contains(name)
        }
        return negated ? !base : base
    }

    private static func normalized(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}
