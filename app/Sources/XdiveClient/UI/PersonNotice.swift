import SwiftUI

/// One line from xDive and one button only the person presses. It stays until they answer.
public struct PersonNotice: Equatable {
    public let text: String
    public let button: String
    public let close: String
    let shown: Double
    let press: () -> Void
    let dismiss: () -> Void
    public static func == (a: Self, b: Self) -> Bool { a.text == b.text && a.button == b.button && a.close == b.close && a.shown == b.shown }
}

extension BuddyModel {
    public func tell(_ text: String, button: String, close: String = "Not now", dismiss: @escaping () -> Void = {}, press: @escaping () -> Void) {
        notice = PersonNotice(text: text, button: button, close: close, shown: clock(), press: press, dismiss: dismiss)
        cardDisplay = Displays.containing(Displays.pointer)?.id ?? CGMainDisplayID()
        Announcer.shared.announce(text, high: true)
    }

    /// Clears a notice that was already answered elsewhere, without running its callbacks.
    public func clearNotice(ifText text: String) {
        if notice?.text == text { notice = nil }
    }

    /// Like an approval: only the person's own press counts, and never one that was already on its way.
    public func answerNotice(_ pressed: Bool) {
        guard let told = notice else { return }
        if pressed, let why = Self.approvalRefusal(sinceShown: clock() - told.shown, injected: injectedReason()) {
            onLog?("notice \"\(told.button)\": press ignored: \(why)")
            return
        }
        if !pressed, let why = injectedReason() {
            onLog?("notice \"\(told.close)\": close ignored: \(why)")
            return
        }
        notice = nil
        if pressed { told.press() } else { told.dismiss() }
    }
}

struct CardFrameKey: PreferenceKey {
    static let defaultValue: CGRect = .null
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let next = nextValue()
        if !next.isNull { value = next }
    }
}
