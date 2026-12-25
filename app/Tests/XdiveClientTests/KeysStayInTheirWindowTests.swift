import AppKit
import CoreGraphics
import Foundation
import Testing
import XdiveCore
@testable import XdiveClient

/// What an AI types goes where it works, and it hears when it doesn't. The person may have the same app open beside it.
@Suite struct KeysStayInTheirWindowTests {
    private let page = CGRect(x: -1280, y: 1149, width: 1280, height: 768)
    private let mapping = Mapping(shotW: 1280, shotH: 800, display: DisplayGeometry(id: 7, x: -1280, y: 1117, widthPt: 1280, heightPt: 800, scale: 1))

    private func hands(_ mode: InputMode = .background) -> (Executor, RecordingPoster) {
        let poster = RecordingPoster(), executor = Executor(mode: mode, targetApp: mode == .drive ? nil : "com.apple.finder", poster: poster)  // it always runs
        executor.preferAX = false
        return (executor, poster)
    }

    /// Seen in the real app: the words were gone, and the AI heard "ok".
    @Test func anAppWithoutAWindowIsNotTypedInButStillHearsAShortcut() {
        let (executor, poster) = hands()
        executor.hasWindow = { _ in false }
        let out = executor.execute(.type(text: "hi"), mapping: mapping)
        #expect(!out.ok && out.error == Executor.noWindow && poster.log.isEmpty)
        #expect(executor.execute(.press(keys: ["cmd", "n"]), mapping: mapping).ok && !poster.log.isEmpty, "that is how it gets a window")
        executor.hasWindow = { _ in true }
        #expect(executor.execute(.type(text: "hi"), mapping: mapping).ok)
    }

    /// The person clicks into their own window of the same app while the AI's long text is on its way.
    @Test(arguments: [InputMode.background, .drive]) func longTextStopsWhenTheCursorGoesToAnotherWindowOfTheSameApp(mode: InputMode) {
        let (executor, poster) = hands(mode)
        (executor.hasWindow, executor.frontmostPID, executor.appName) = ({ _ in true }, { 7 }, { _ in "Notes" })
        executor.cursorsWindow = { [page] _ in poster.log.filter { $0.0.kind == .unicode }.count < 3 ? ("Its page", page, 1) : ("The person's letter", page, 2) }
        let short = executor.execute(.type(text: "hi"), mapping: mapping)
        #expect(short.observed["window"] == "Its page" && short.observed["app"] == "Notes", "the answer says where it went")
        let out = executor.execute(.type(text: String(repeating: "abcdefghij", count: 40)), mapping: mapping)
        #expect(!out.ok && out.error == Executor.targetChanged)
        #expect(poster.log.filter { $0.0.kind == .unicode }.count == 3 && executor.held.isEmpty)
    }

    /// Seen in the real app: the person clicked into their letter, and from then on it got everything the AI typed.
    @Test(arguments: [InputMode.background, .drive]) func keysNeverFollowThePersonIntoAnotherWindow(mode: InputMode) {
        let poster = RecordingPoster(), executor = Executor(mode: mode, targetApp: mode == .drive ? nil : "com.apple.finder", poster: poster)
        var windows: [(title: String, frame: CGRect, id: CFHashCode)] = [("Its page", page, 1), ("The person's letter", page, 2)], cursor = 0
        var frontmost: pid_t = mode == .drive ? 7 : 1
        (executor.preferAX, executor.frontmostPID) = (false, { frontmost })
        executor.hasWindow = { _ in true }
        (executor.windowsOf, executor.cursorsWindow) = ({ _ in windows }, { _ in windows[cursor] })
        (executor.personPause, executor.personClick) = ({ 9 }, { 9 })
        func act(_ command: Command, then: () -> Void = {}) -> String? {
            executor.inItsWindow(command, mapping: mapping) { defer { then() }; return executor.execute(command, mapping: mapping) }.error
        }
        // Its very first words are broken off by the click.
        executor.cursorsWindow = { _ in windows[poster.log.contains { $0.0.kind == .unicode } ? 1 : 0] }
        #expect(act(.type(text: String(repeating: "abcdefghij", count: 40))) == Executor.targetChanged)
        cursor = 1
        executor.cursorsWindow = { _ in windows[cursor] }
        #expect(act(.press(keys: ["cmd", "a"])) == Executor.cursorElsewhere("The person's letter", "Its page"))
        cursor = 0
        #expect(act(.type(text: "one")) == nil)
        cursor = 1
        let sent = poster.log.count, why = Executor.cursorElsewhere("The person's letter", "Its page")
        #expect(act(.type(text: "two")) == why && act(.press(keys: ["cmd", "a"])) == why && poster.log.count == sent)
        _ = executor.inItsWindow(.pressElement(n: 1), mapping: mapping) { ExecOutcome(ok: true, via: "ax-press") }
        #expect(act(.type(text: "two")) == why, "a button pressed by name doesn't make the person's window its own")
        let spot = Command.click(x: Int(page.midX) + 1280, y: Int(page.midY) - 1117, button: .left, count: 1)
        _ = executor.inItsWindow(spot, mapping: mapping) { ExecOutcome(ok: true, via: "pid-events") }
        #expect(act(.type(text: "two")) == nil, "it clicked there itself")
        cursor = 0
        #expect(act(.type(text: "three")) == Executor.cursorElsewhere("Its page", "The person's letter"))
        _ = executor.inItsWindow(spot, mapping: mapping) { ExecOutcome(ok: true, via: "pid-events") }
        #expect(act(.press(keys: ["cmd", "`"])) { cursor = 1 } == nil)
        #expect(act(.type(text: "four")) == nil, "it went there itself")
        #expect(act(.press(keys: ["cmd", "n"])) == nil)
        windows.append(("New", page, 3)); cursor = 2
        #expect(act(.type(text: "five")) == nil, "a new window may come a moment later")
        windows.append(("The person's new one", page, 4)); cursor = 3
        #expect(act(.type(text: "six")) == Executor.cursorElsewhere("The person's new one", "New"), "typing opens no window")
        windows.removeLast(2); cursor = 1
        #expect(act(.press(keys: ["cmd", "a"])) == Executor.windowClosed("The person's letter", "New"))
        #expect(act(.press(keys: ["cmd", "n"])) == nil, "a new window harms nothing")
        windows.append(("Another", page, 5)); cursor = 2
        #expect(act(.type(text: "six")) == nil, "it came a moment later")
        #expect(act(.press(keys: ["cmd", "w"])) { windows.removeLast(); cursor = 0 } == nil)
        #expect(act(.type(text: "six")) == nil, "it closed that one itself")
        // Seen in the real app: it closed in the very moment after a word went in.
        windows.append(("Another", page, 6))
        #expect(act(.press(keys: ["cmd", "n"])) { cursor = 2 } == nil)
        #expect(act(.type(text: "seven")) { windows.removeLast(); cursor = 1 } == nil)
        #expect(act(.type(text: "seven")) == Executor.windowClosed("The person's letter", "Another"))
        cursor = 0
        _ = executor.inItsWindow(spot, mapping: mapping) { ExecOutcome(ok: true, via: "pid-events") }
        guard mode == .background else { return }
        // The person clicks into theirs in the very moment the AI presses something.
        #expect(act(.press(keys: ["down"])) { cursor = 1; frontmost = NSWorkspace.shared.runningApplications.first { $0.bundleIdentifier == "com.apple.finder" }!.processIdentifier
            executor.personPause = { 0 } } == nil)
        #expect(act(.type(text: "seven")) == why)
    }

    /// Seen in the real app: xDive started in dry-run, an AI switched it to drive, heard "ok" for every press, and nothing was pressed.
    @Test func whatPostsTheKeysChangesWithTheMode() {
        let executor = Executor(mode: .dryRun)
        #expect(executor.poster is RecordingPoster)
        for (mode, isReal) in [(InputMode.background, true), (.dryRun, false), (.drive, true), (.guide, false)] {
            executor.mode = mode
            #expect(executor.poster is CGEventPoster == isReal, "\(mode)")
        }
        let poster = RecordingPoster(), given = Executor(mode: .background, poster: poster)
        given.mode = .drive
        #expect(given.poster as? RecordingPoster === poster, "one that was given stays")
    }
}
