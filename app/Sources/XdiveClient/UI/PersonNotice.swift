import SwiftUI

/// One line from xDive and one button only the person presses. It stays until they answer.
public struct PersonNotice: Equatable {
    public let text: String
    public let button: String
    let shown: Double
    let press: () -> Void
    public static func == (a: Self, b: Self) -> Bool { a.text == b.text && a.button == b.button && a.shown == b.shown }
}

extension BuddyModel {
    public func tell(_ text: String, button: String, press: @escaping () -> Void) {
        notice = PersonNotice(text: text, button: button, shown: clock(), press: press)
        cardDisplay = Displays.containing(Displays.pointer)?.id ?? CGMainDisplayID()
        Announcer.shared.announce(text, high: true)
    }

    /// Like an approval: only the person's own press counts, and never one that was already on its way.
    public func answerNotice(_ pressed: Bool) {
        guard let told = notice else { return }
        if pressed, let why = Self.approvalRefusal(sinceShown: clock() - told.shown, injected: injectedReason()) {
            onLog?("notice \"\(told.button)\": press ignored: \(why)")
            return
        }
        notice = nil
        if pressed { told.press() }
    }
}

struct CardFrameKey: PreferenceKey {
    static let defaultValue: CGRect = .null
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let next = nextValue()
        if !next.isNull { value = next }
    }
}
