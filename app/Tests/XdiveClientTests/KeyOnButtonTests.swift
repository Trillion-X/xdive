import CoreGraphics
import Foundation
import Testing
import XdiveCore
@testable import XdiveClient

/// Tab to "Delete account", then Return: nobody was asked. A key that presses a button waits until that button is judged.
@Suite struct KeyOnButtonTests {
    private func hands(_ mode: InputMode, _ now: @escaping () -> KeyOnButton?) -> (Executor, RecordingPoster) {
        let poster = RecordingPoster(), executor = Executor(mode: mode, poster: poster)
        if mode != .drive { executor.aimAtAMadeUpApp() }
        executor.preferAX = false
        (executor.hasWindow, executor.frontmostPID) = ({ _ in true }, { 7 })
        executor.whoHasTheKeys = { 7 }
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

    /// The way a command of an AI takes, with a thing it names and without: the yes counts for that one command.
    @Test func aYesCountsForOneCommand() {
        let (executor, poster) = hands(.background) { button("Pay now") }
        let press = { (key: KeyOnButton?) in
            executor.inItsWindow(.type(text: "\n"), mapping: nil, judged: key) { executor.execute(.type(text: "\n"), mapping: nil) }
        }
        let look = press(nil)
        #expect(look.error == "needs_a_look" && poster.log.isEmpty)
        #expect(press(look.heldBack).ok)
        #expect(press(nil).error == "needs_a_look")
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

    /// `type #1 "Berlin\n"`: the yes for "Pay now" goes along with the text for a field the AI names too, and counts once.
    @MainActor @Test func theYesArrivesWithATextForANamedField() async throws {
        var config = SessionConfig()
        (config.mode, config.captureEnabled) = (.background, false)
        let session = ClientSession(config: config, overlay: OverlayController())
        var arrived: [String?] = [], done = 0
        // Asked right before the command runs. With no app picked it's refused after that, so nothing is typed.
        session.executor.cursorsWindow = { _ in
            arrived.append(session.executor.judged?.says["presses"])
            return nil
        }
        session.events.commandDone = { _, _ in done += 1 }
        var info = AXElementInfo(role: "AXTextField", title: "City", x: 880, y: 490, w: 40, h: 20)
        info.n = 1
        let field = ElementSnapshot(role: "AXTextField", name: "City", frame: [880, 490, 40, 20], enabled: true, pid: 1)
        let table = session.tables.add([ElementEntry(info: info, actionable: true, snapshot: field, ref: AXNode.application(pid: 1))])
        func command(_ id: String, judged: String?) -> WireCommand {
            var command = WireCommand(cmdID: id, line: #"type #1 "Berlin\n""#, mode: "background", element: .init(table: table, n: 1))
            command.judged = judged
            return command
        }
        let first = command("c1", judged: nil)
        var held = ExecOutcome(ok: false, error: "needs_a_look", via: "none")
        held.heldBack = button("Pay now")
        session.inFlight = first
        session.finish(first, held)
        session.queue = [command("c2", judged: "c1"), command("c3", judged: nil)]
        session.pump()
        let end = Date().addingTimeInterval(20)
        while done < 3, Date() < end { try await Task.sleep(nanoseconds: 5_000_000) }
        #expect(arrived == ["Pay now", nil] && session.executor.postedCount == 0)
    }

    /// Seen in the real app: "Berlin" stood in the field, the AI heard "ok", and the form was never sent.
    @Test(arguments: [InputMode.background, .drive]) func aTextThatEndsWithReturnPressesIt(mode: InputMode) {
        let (executor, poster) = hands(mode) { nil }
        func sends(_ text: String) -> [String] {
            let before = poster.log.count
            #expect(executor.execute(.type(text: text), mapping: nil).ok)
            return poster.log.dropFirst(before).map { $0.0.kind == .unicode ? $0.0.text ?? "" : "\($0.0.kind.rawValue) \($0.0.key ?? "")" }
        }
        #expect(sends("Berlin\n") == ["Berlin\n"], "in a larger text it only begins the next line, and nobody knows what else it is")
        executor.writesInOneLine = { _ in true }
        #expect(sends("Berlin\n") == ["Berlin", "key_down return", "key_up return"])
        #expect(sends("\n") == ["key_down return", "key_up return"])
        #expect(sends("Berlin") == ["Berlin"] && executor.held.isEmpty)
    }

    /// The service says which look it judged. A yes for an older one presses nothing.
    @Test func onlyTheLastLookCounts() async throws {
        let command = try JSONDecoder().decode(WireCommand.self, from: Data(#"{"cmd_id":"c2","line":"press return","judged":"c1"}"#.utf8))
        #expect(command.judged == "c1")
    }

    /// A part of a page, as Safari's and Chrome's engines tell it.
    private final class Part: PagePart {
        let role: String, subrole: String, name: String, enabled: Bool, children: [Part]
        weak var parent: Part?
        var isText: Bool { role == "AXTextField" }
        init(_ role: String = "AXGroup", _ name: String = "", subrole: String = "", enabled: Bool = true, of children: [Part] = []) {
            (self.role, self.name, self.subrole, self.enabled, self.children) = (role, name, subrole, enabled, children)
            for child in children { child.parent = self }
        }
        static func button(_ name: String, enabled: Bool = true) -> Part { Part("AXButton", name, enabled: enabled) }
        static func form(_ children: [Part]) -> Part { Part(subrole: "AXLandmarkForm", of: children) }
    }

    private func pressed(_ field: Part, on page: Part) -> [String] { withExtendedLifetime(page) { KeyOnButton.formButtons(around: field).map(\.name) } }

    /// "Clear" stands beside the field and "Delete account" at the end of the form. Only "Clear" was judged.
    @Test func everyButtonOfTheFormIsJudgedHoweverFarAway() {
        let field = Part("AXTextField")
        let deep = (0..<12).reduce(Part(of: [field, .button("Clear")])) { part, _ in Part(of: [part]) }
        let page = Part("AXWebArea", of: [.button("Delete elsewhere"), .form([deep, Part(of: [.button("Not now", enabled: false)]), Part(of: [Part(of: [.button("Delete account")])])]), .button("Pay elsewhere")])
        #expect(pressed(field, on: page) == ["Clear", "Delete account"])
    }

    @Test func aFieldWithoutAFormAndAFormAsLargeAsThePageTakeTheNearest() {
        let alone = Part("AXTextField")
        #expect(pressed(alone, on: Part("AXWebArea", of: [Part(of: [Part(of: [alone]), .button("Go")]), .button("Delete elsewhere")])) == ["Go"])
        let field = Part("AXTextField"), many = (0..<30).map { Part.button("Delete \($0)") }
        #expect(pressed(field, on: Part("AXWebArea", of: [.form([Part(of: [field, .button("Search")])] + many)])) == ["Search"])
        let outside = Part("AXTextField")
        #expect(pressed(outside, on: Part("AXWebArea", of: [Part(of: [.form([outside]), .button("Send off")])])) == ["Send off"], "a button that stands beside its form")
    }
}
