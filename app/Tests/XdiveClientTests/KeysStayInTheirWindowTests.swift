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
}
