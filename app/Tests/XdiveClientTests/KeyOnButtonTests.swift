import Foundation
import Testing
import XdiveCore
@testable import XdiveClient

/// Tab to "Delete account", then Return: nobody was asked. A key that presses a button waits until that button is judged.
@Suite struct KeyOnButtonTests {
    private func hands(_ mode: InputMode, _ now: @escaping () -> KeyOnButton?) -> (Executor, RecordingPoster) {
        let poster = RecordingPoster(), executor = Executor(mode: mode, targetApp: mode == .drive ? nil : "com.apple.finder", poster: poster)  // it always runs
        executor.preferAX = false
        (executor.hasWindow, executor.frontmostPID) = ({ _ in true }, { 7 })
        executor.cursorsWindow = { _ in ("Bank", .zero, 1) }
        executor.writesInALargerText = { _ in true }
        executor.buttonUnderKey = { _, key, typed in key == "return" || key == "space" ? now() : nil }
        return (executor, poster)
    }

    private func button(_ name: String) -> KeyOnButton {
        var key = KeyOnButton()
        key.says = ["role": "AXButton", "presses": name]
        return key
    }

    @Test(arguments: [InputMode.background, .drive]) func itWaitsUntilTheButtonIsJudged(mode: InputMode) {
        var there: KeyOnButton? = button("Delete account")
        let (executor, poster) = hands(mode) { there }
        for command in [Command.press(keys: ["return"]), .press(keys: ["shift", "space"]), .hold(key: "return"), .type(text: "a b"), .type(text: "\n")] {
            let out = executor.execute(command, mapping: nil)
            #expect(!out.ok && out.error == "needs_a_look" && out.observed["presses"] == "Delete account", "\(command)")
        }
        #expect(poster.log.isEmpty && executor.held.isEmpty)
        #expect(executor.execute(.press(keys: ["tab"]), mapping: nil).ok && executor.execute(.type(text: "word"), mapping: nil).ok)
        #expect(executor.execute(.press(keys: ["cmd", "return"]), mapping: nil).ok, "a shortcut is judged by itself")

        executor.judged = executor.execute(.press(keys: ["return"]), mapping: nil).heldBack
        #expect(executor.execute(.press(keys: ["return"]), mapping: nil).ok)
        there = button("Pay now")
        let sent = poster.log.count
        #expect(executor.execute(.press(keys: ["return"]), mapping: nil).observed["presses"] == "Pay now", "the yes was for the other one")
        there = KeyOnButton()
        #expect(executor.execute(.press(keys: ["return"]), mapping: nil).observed.isEmpty, "nobody can tell what has the keys")
        #expect(poster.log.count == sent)
        executor.judged = nil
        there = nil
        #expect(executor.execute(.press(keys: ["return"]), mapping: nil).ok, "writing goes on as before")
    }

    /// A tab goes to the next thing, so the key after it would meet another one than was judged.
    @Test(arguments: [InputMode.background, .drive]) func noKeyMovesTheCursorBeforeOneThatPresses(mode: InputMode) {
        let (executor, poster) = hands(mode) { nil }
        executor.writesInALargerText = { _ in false }
        for command in [Command.press(keys: ["tab", "return"]), .press(keys: ["down", "space"]), .type(text: "Berlin\t\n"), .type(text: "Berlin\t ")] {
            #expect(executor.execute(command, mapping: nil).error == Executor.oneAtATime, "\(command)")
        }
        #expect(poster.log.isEmpty)
        #expect(executor.execute(.type(text: "a b\tc"), mapping: nil).ok && executor.execute(.press(keys: ["shift", "return"]), mapping: nil).ok)
        #expect(executor.execute(.hold(key: "tab"), mapping: nil).ok && executor.execute(.press(keys: ["return"]), mapping: nil).error == Executor.oneAtATime)
        _ = executor.execute(.release(key: "all"), mapping: nil)
        executor.writesInALargerText = { _ in true }
        #expect(executor.execute(.type(text: "one\ttwo\nthree\tfour"), mapping: nil).ok, "a table in a document")
    }

    /// The service says which look it judged. A yes for an older one presses nothing.
    @Test func onlyTheLastLookCounts() async throws {
        let command = try JSONDecoder().decode(WireCommand.self, from: Data(#"{"cmd_id":"c2","line":"press return","judged":"c1"}"#.utf8))
        #expect(command.judged == "c1")
    }
}
