import SwiftUI

/// One line from xDive and one button only the person presses. It stays until they answer.
public struct PersonNotice: Equatable {
    public let id: String
    public let text: String
    /// What it is made of, for whoever wants to know. It opens with a click on the line.
    public var details: [String] = []
    /// Who caused it (an actor id), when known.
    public var by: String? = nil
    public let button: String
    public let close: String
    public let mark: String?
    /// Waits in the bell list and Voice settings instead of opening a floating bar when no cursor carries it.
    public var isQuiet: Bool = false
    /// Opening a picker leaves the notice waiting until a choice is saved.
    var dismissOnPress = true
    public var problem: String?
    public var busy: Bool
    let shown: Double
    let handle: (Bool) -> Void
    let asyncHandle: (@MainActor (Bool) async -> String?)?
    public var identity: String { "\(id)\0\(mark ?? "")" }

    /// On that AI's own card its name is already there, so a leading "<Name> " drops unless it joins several names.
    public func textOnCard(for actorName: String) -> String {
        let prefix = actorName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prefix.isEmpty, text.hasPrefix(prefix) else { return text }
        let rest = text.dropFirst(prefix.count)
        guard rest.first == " " else { return text }
        let trimmed = rest.dropFirst()
        guard let first = trimmed.first, !trimmed.lowercased().hasPrefix("and ") else { return text }
        return first.uppercased() + trimmed.dropFirst()
    }

    public static func == (a: Self, b: Self) -> Bool {
        a.id == b.id && a.text == b.text && a.details == b.details && a.by == b.by && a.button == b.button && a.close == b.close
            && a.mark == b.mark && a.isQuiet == b.isQuiet && a.dismissOnPress == b.dismissOnPress && a.problem == b.problem && a.busy == b.busy && a.shown == b.shown
    }
}

extension BuddyModel {
    public func tell(_ text: String, id: String = UUID().uuidString, by: String? = nil, button: String, close: String = "Not now",
                     isQuiet: Bool = false, dismissOnPress: Bool = true, dismiss: @escaping () -> Void = {}, press: @escaping () -> Void) {
        enqueueNotice(PersonNotice(id: id, text: text, by: by, button: button, close: close, mark: nil, isQuiet: isQuiet, dismissOnPress: dismissOnPress, problem: nil, busy: false, shown: clock(),
                                   handle: { $0 ? press() : dismiss() }, asyncHandle: nil))
    }

    /// A notice whose answer goes to the service: it stays until the service takes it, and shows any failure in plain words.
    public func tell(_ text: String, details: [String] = [], id: String = UUID().uuidString, mark: String? = nil, by: String? = nil, button: String, close: String = "Not now",
                     isQuiet: Bool = false, answer: @escaping @MainActor (Bool) async -> String?) {
        enqueueNotice(PersonNotice(id: id, text: text, details: details, by: by, button: button, close: close, mark: mark, isQuiet: isQuiet, problem: nil, busy: false, shown: clock(),
                                   handle: { _ in }, asyncHandle: answer))
    }

    private func enqueueNotice(_ next: PersonNotice) {
        if let idx = notices.firstIndex(where: { $0.id == next.id }) {
            let existing = notices[idx]
            let same = existing.text == next.text && existing.mark == next.mark
            notices[idx] = PersonNotice(id: next.id, text: next.text, details: next.details, by: next.by, button: next.button, close: next.close,
                                        mark: next.mark, isQuiet: next.isQuiet, dismissOnPress: next.dismissOnPress,
                                        problem: same ? existing.problem : nil,
                                        busy: same ? existing.busy : false,
                                        shown: same ? existing.shown : next.shown,
                                        handle: next.handle, asyncHandle: next.asyncHandle)
            promoteNonQuietIfNeeded()
            return
        }
        // A quiet notice never holds back a non-quiet one, unless it is busy with an answer.
        let insertAt = next.isQuiet ? notices.count : (notices.firstIndex(where: { $0.isQuiet && !$0.busy }) ?? notices.count)
        notices.insert(next, at: insertAt)
        if insertAt == 0, !next.isQuiet {
            cardDisplay = Displays.containing(Displays.pointer)?.id ?? CGMainDisplayID()
            Announcer.shared.announce(next.text, high: true)
        }
    }

    private func promoteNonQuietIfNeeded() {
        guard let first = notices.first, first.isQuiet, !first.busy,
              let nextLoud = notices.firstIndex(where: { !$0.isQuiet }) else { return }
        let loud = notices.remove(at: nextLoud)
        notices.insert(loud, at: 0)
        showNextNotice()
    }

    /// Clears a notice that was already answered elsewhere, without running its callbacks.
    public func clearNotice(id: String) {
        let wasFront = notices.first?.id == id
        notices.removeAll { $0.id == id }
        if wasFront { showNextNotice() }
    }

    public func clearNotice(ifText text: String) {
        let wasFront = notices.first?.text == text
        notices.removeAll { $0.text == text }
        if wasFront { showNextNotice() }
    }

    private func showNextNotice() {
        guard let first = notices.first else { return }
        notices[0] = PersonNotice(id: first.id, text: first.text, details: first.details, by: first.by, button: first.button, close: first.close,
                                  mark: first.mark, isQuiet: first.isQuiet, dismissOnPress: first.dismissOnPress, problem: first.problem, busy: first.busy, shown: clock(),
                                  handle: first.handle, asyncHandle: first.asyncHandle)
        if !first.isQuiet {
            cardDisplay = Displays.containing(Displays.pointer)?.id ?? CGMainDisplayID()
            Announcer.shared.announce(first.text, high: true)
        }
    }

    /// Like an approval: only the person's own press counts, and never one that was already on its way.
    public func answerNotice(_ pressed: Bool, to id: String? = nil, mark: String? = nil) {
        let idx: Int
        if let id {
            guard let found = notices.firstIndex(where: { $0.id == id }) else { return }
            idx = found
        } else {
            guard !notices.isEmpty else { return }
            idx = 0
        }
        let told = notices[idx]
        guard !told.busy else { return }
        if let id, told.id != id || told.mark != mark { return }
        if id == nil, let mark, told.mark != mark { return }
        if let why = Self.approvalRefusal(sinceShown: clock() - told.shown, injected: injectedReason()) {
            onLog?("notice \"\(pressed ? told.button : told.close)\": press ignored: \(why)")
            return
        }
        if let asyncHandle = told.asyncHandle {
            notices[idx].busy = true
            notices[idx].problem = nil
            let noticeID = told.id
            let answeredMark = told.mark
            let answeredText = told.text
            Task { @MainActor [weak self] in
                let problem = await asyncHandle(pressed)
                guard let self else { return }
                guard let current = self.notices.firstIndex(where: { $0.id == noticeID }) else { return }
                // If a newer change already replaced the notice, leave it waiting for a fresh press.
                guard self.notices[current].mark == answeredMark && self.notices[current].text == answeredText else { return }
                if let problem {
                    self.notices[current].busy = false
                    self.notices[current].problem = problem
                    self.promoteNonQuietIfNeeded()
                } else {
                    self.clearNotice(id: noticeID)
                }
            }
            return
        }
        if !pressed || told.dismissOnPress {
            notices.remove(at: idx)
            if idx == 0 { showNextNotice() }
        }
        told.handle(pressed)
    }
}

struct CardFrameKey: PreferenceKey {
    static let defaultValue: CGRect = .null
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let next = nextValue()
        if !next.isNull { value = next }
    }
}
