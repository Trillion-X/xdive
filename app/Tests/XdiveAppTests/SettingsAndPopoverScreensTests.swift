import AppKit
import SwiftUI
import Testing
import TrillionScreens
@testable import XdiveApp
import XdiveClient
import XdiveCore

/// In the same suite as the other window tests, because two windows that take the focus at once disturb each other.
extension OpenedScreensTests {
    @Test func checkAgainFetchesTheInbox() async throws {
        let state = try sampleState()
        state.controlSocketSend = { _, request, _ in
            guard request["op"] as? String == "drop_list" else { return ["ok": false] }
            return ["ok": true, "drops": [["drop_id": "fresh", "from_actor_id": "actor:maya", "to_actor_id": "actor:local",
                     "payload_kind": "note", "delivered_channel": "inbox", "acked": false, "payload": ["text": "Hello"]]]]
        }
        try await withAScreenReader {
            let window = hidden(PopoverView(state: state).dropsInboxPopoverView, size: CGSize(width: 320, height: 240))
            try await settle(window)
            try press("Check again", in: window.contentView)
            try await settle(window)
            #expect(state.dropsInbox.first?.id == "fresh")
        }
    }

    /// Reads the heading each pane draws, not the name of the pane that was asked for.
    @Test func everyPaneOpensAsItself() async throws {
        try await withAScreenReader {
            let navigation = SettingsNavigationState()
            let window = hidden(SettingsView(state: try sampleState(), navigation: navigation), size: CGSize(width: 820, height: 600))
            for pane in SettingsView.Pane.allCases {
                navigation.navigate(to: pane)
                try await settle(window, 12)
                let headings = labels(in: window.contentView, role: "AXHeading")
                #expect(SettingsView.Pane.allCases.filter { headings.contains($0.rawValue) } == [pane])
                #expect(ScreenOpener().row(pane.address)?.title == pane.rawValue)
            }
        }
    }

    @Test func aPaneKeepsItsTextFocusAndScrollWhileSettingsRedraws() async throws {
        let state = try sampleState()
        let navigation = SettingsNavigationState(selectedPane: .privacy)
        let window = hidden(SettingsView(state: state, navigation: navigation), size: CGSize(width: 820, height: 600))
        try await settle(window, 12)
        // The page builds a row once you scroll near it, and the field stands further down.
        let scroll = try #require(views(NSScrollView.self, in: window.contentView).first { $0.convert($0.bounds, to: nil).minX > 200 && $0.bounds.height > 300 })
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 200))
        try await settle(window)
        // The page's only field; the other one is the search in the sidebar.
        func note() -> NSTextField? { views(NSTextField.self, in: window.contentView).first { $0.convert($0.bounds, to: nil).minX > 300 } }
        let field = try #require(note())
        window.makeFirstResponder(field)
        let editor = try #require(window.firstResponder as? NSTextView)
        editor.insertText("remember this", replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(field.enclosingScrollView === scroll)
        let kept = try await keepsTheFocus(field, in: window) {
            for _ in 0..<3 {
                state.objectWillChange.send()
                try await settle(window)
            }
        }
        #expect(kept)
        #expect(note() === field && field.stringValue == "remember this")
        #expect(scroll.contentView.bounds.origin.y == 200)

        // Another pane and back: what was typed belongs to Settings and stays.
        navigation.navigate(to: .about)
        try await settle(window, 12)
        #expect(note() == nil)
        navigation.navigate(to: .privacy)
        try await settle(window, 12)
        #expect(note()?.stringValue == "remember this")
    }

    @Test func cardsComeAndGoWhileTheMessageBoxKeepsItsTextAndFocus() async throws {
        let state = try sampleState()
        state.status = .connected
        state.actors = [ActorSeen(id: "live:1", name: "Ada", voice: nil, working_on: nil, speaking: false, provider: "claude", on_call: true)]
        let window = hidden(PopoverView(state: state, maximumHeight: 900, initialComposerOpen: true),
                            size: CGSize(width: PopoverView.fixedWidth, height: 500))
        defer { window.close() }
        try await settle(window)
        let view = try #require(window.contentView)
        func composer() -> NSView? {
            if let input = views(NSTextView.self, in: view).first(where: { $0.isEditable && !$0.isFieldEditor }) {
                return input
            }
            return views(NSTextField.self, in: view).first(where: \.isEditable)
        }
        let field = try #require(composer())
        window.makeFirstResponder(field)
        let editor = try #require(window.firstResponder as? NSTextView)
        editor.insertText("hello there", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await settle(window)
        let quiet = view.fittingSize.height

        let cards: [(name: String, show: () -> Void, hide: () -> Void)] = [
            ("update", { state.updateNote = "Version 9 is ready" }, { state.updateNote = nil }),
            ("talk moved", { state.talkMovedNote = "Talk moved" }, { state.talkMovedNote = nil }),
            ("problem", { (state.answer, state.answerIsProblem) = ("It broke", true) }, { (state.answer, state.answerIsProblem) = (nil, false) }),
        ]
        for card in cards {
            let kept = try await keepsTheFocus(field, in: window) {
                card.show()
                try await settle(window)
                #expect(view.fittingSize.height > quiet + 10, "\(card.name) did not show")
                card.hide()
                try await settle(window, 12)
                #expect(view.fittingSize.height == quiet, "\(card.name) stayed")
            }
            #expect(kept, "\(card.name) took the focus")
            let draft = (field as? NSTextView)?.string ?? (field as? NSTextField)?.stringValue
            #expect(composer() === field && draft == "hello there", "\(card.name)")
        }
    }
}

/// Whether the field still has the focus after `happening`. A text field that gets it in another window takes it away from this
/// one, and tests run side by side, so losing it once proves nothing. What `happening` takes away, it takes every time.
@MainActor private func keepsTheFocus(_ field: NSView, in window: NSWindow, while happening: () async throws -> Void) async throws -> Bool {
    for _ in 0..<5 {
        let focused = window.firstResponder as? NSTextView
        if focused !== field, focused?.delegate !== field { window.makeFirstResponder(field) }
        let editor = try #require(window.firstResponder as? NSTextView)
        try await happening()
        if window.firstResponder === editor { return true }
    }
    return false
}

/// SwiftUI describes its views only while something like a screen reader asks. It is one switch for the whole run and
/// tests run side by side, so the last one still looking is the one that turns it off.
@MainActor private var looking = 0
@MainActor func withAScreenReader(_ look: () async throws -> Void) async rethrows {
    let reading = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
    _ = NSApplication.shared
    looking += 1
    NSApp.accessibilitySetValue(true, forAttribute: reading)
    defer {
        looking -= 1
        if looking == 0 { NSApp.accessibilitySetValue(false, forAttribute: reading) }
    }
    try await look()
}

/// The switch of the camera's hands is one for the whole run, too. Whoever turns it is alone with it, and leaves it as it was.
@MainActor private var handsAreTaken = false
@MainActor func withTheHandsSwitch(_ look: (MultimodalGazeGesturesStore) async throws -> Void) async throws {
    while handsAreTaken { try await Task.sleep(for: .milliseconds(5)) }
    let camera = MultimodalGazeGesturesStore.shared, before = camera.handGesturesEnabled
    handsAreTaken = true
    defer { (camera.handGesturesEnabled, handsAreTaken) = (before, false) }
    try await look(camera)
}

/// What a screen reader would say for each thing in the view.
@MainActor func labels(in element: Any?, role: String? = nil, depth: Int = 0) -> [String] {
    guard let element = element as? NSObject, depth < 60 else { return [] }
    func ask(_ name: String) -> Any? {
        let question = NSSelectorFromString(name)
        return element.responds(to: question) ? element.perform(question)?.takeUnretainedValue() : nil
    }
    let own = role == nil || ask("accessibilityRole") as? String == role ? ["accessibilityLabel", "accessibilityValue"].compactMap { ask($0) as? String } : []
    return own + ((ask("accessibilityChildren") as? [Any]) ?? []).flatMap { labels(in: $0, role: role, depth: depth + 1) }
}
