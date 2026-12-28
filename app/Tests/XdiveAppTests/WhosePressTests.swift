import AppKit
import XCTest
@testable import XdiveApp
@testable import XdiveClient
@testable import XdiveCore

/// Takes a click out of the app's own line of events. macOS allows that only to a program whose main thread runs like an app's,
/// as it does under XCTest. Under Swift Testing it may end the whole run (NSAssertMainEventQueueIsCurrentEventQueue).
final class WhosePressTests: XCTestCase {
    /// What sends, saves and shares asks this first. A click of an AI carries xDive's own mark.
    @MainActor func testAPressAnAIMadeIsNotTheirs() throws {
        let app = MadeUpApp()
        defer { app.forget() }
        let host = app.moments.host
        for (mark, isTheirs) in [(Xdive.eventTag, false), (0, true)] {
            let press = try XCTUnwrap(CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: .zero, mouseButton: .left))
            press.setIntegerValueField(.eventSourceUserData, value: mark)
            NSApplication.shared.postEvent(try XCTUnwrap(NSEvent(cgEvent: press)), atStart: true)
            _ = NSApplication.shared.nextEvent(matching: .leftMouseUp, until: nil, inMode: .default, dequeue: true)
            XCTAssertEqual(host.isTheirs(), isTheirs)
        }
    }
}
