import Foundation
import ScreenCaptureKit
import Testing
@testable import XdiveClient

/// Now and then macOS says at once that the person doesn't allow the screen, though they do.
@Suite struct ScreenAskTests {
    /// Asks macOS, which says no to the first `noes` questions. How often it was asked, and whether it said yes in the end.
    private func ask(_ noes: Int, _ no: Error = SCStreamError(.userDeclined), isAllowed: Bool = true, takes: Double = 0.01) async -> (asked: Int, isYes: Bool) {
        var asked = 0, time = 100.0
        let isYes = try? await ScreenCapturer.onceMore(isAllowed: { isAllowed }, now: { time }) { () -> Bool in
            asked += 1
            time += takes
            if asked <= noes { throw no }
            return true
        }
        return (asked, isYes ?? false)
    }

    @Test func aNoThatComesAtOnceIsAskedAboutOnceMore() async {
        #expect(await ask(0) == (1, true))
        #expect(await ask(1) == (2, true))
        #expect(await ask(2) == (2, false))
    }

    @Test func thePersonsOwnNoStays() async {
        #expect(await ask(1, isAllowed: false) == (1, false))
        #expect(await ask(1, takes: 0.4) == (1, false))
    }

    @Test func whateverElseGoesWrongStays() async { #expect(await ask(1, SCStreamError(.failedToStart)) == (1, false)) }
}
