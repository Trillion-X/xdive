import Foundation
import SwiftUI

/// Keyboard moves through a dropdown's options. Pure, so the view and the tests use one rule.
/// Disabled options are passed over; a divider is not an option.
enum DropdownKeys {
    /// The next enabled option in a direction (step +1 down, -1 up). With no current option, the first (or last) enabled one.
    /// With no further enabled option that way, it stays on the current one, or lands on the edge when the current one is disabled.
    static func moved<Value: Hashable>(
        from current: Value?,
        by step: Int,
        in options: [ScreenLookDropdownOption<Value>]
    ) -> Value? {
        let enabled = options.indices.filter { options[$0].isEnabled }
        guard let first = enabled.first, let last = enabled.last else { return nil }
        guard let current, let here = options.firstIndex(where: { $0.value == current }) else {
            return options[step > 0 ? first : last].value
        }
        let ahead = step > 0 ? enabled.first(where: { $0 > here }) : enabled.last(where: { $0 < here })
        if let ahead { return options[ahead].value }
        return options[enabled.contains(here) ? here : (step > 0 ? last : first)].value
    }

    /// The first enabled option whose label starts with the typed text (case and accents ignored).
    static func typed<Value: Hashable>(_ text: String, in options: [ScreenLookDropdownOption<Value>]) -> Value? {
        guard !text.isEmpty else { return nil }
        return options.first { option in
            option.isEnabled
                && option.label.range(of: text, options: [.caseInsensitive, .diacriticInsensitive, .anchored]) != nil
        }?.value
    }

    /// The options that have every typed word in their label or their group's name (case and accents ignored), in the same order.
    static func found<Value: Hashable>(_ text: String, in options: [ScreenLookDropdownOption<Value>]) -> [ScreenLookDropdownOption<Value>] {
        let words = text.split(separator: " ")
        return options.filter { option in
            let says = "\(option.label) \(option.group ?? "")"
            return words.allSatisfy { says.localizedStandardContains($0) }
        }
    }

    static func isEnabled<Value: Hashable>(_ value: Value, in options: [ScreenLookDropdownOption<Value>]) -> Bool {
        options.contains { $0.value == value && $0.isEnabled }
    }

    /// Letters, digits, punctuation, symbols and spaces, without Command or Control: the keys that jump to an option.
    static func isTypeable(_ press: KeyPress) -> Bool {
        guard !press.characters.isEmpty, press.modifiers.isDisjoint(with: [.command, .control]) else { return false }
        return press.characters.allSatisfy { $0.isLetter || $0.isNumber || $0.isPunctuation || $0.isSymbol || $0 == " " }
    }
}
