import Foundation
import Testing
@testable import XdiveClient

/// Seen with a page of ours in Dia: the drop-down said "ok" and stayed closed, and an address was refused right after Dia was chosen.
struct ErrandsInABrowserTests {
    @Test func aClickOpensADropDownAndOnlyPutsTheCursorInAnOrdinaryField() {
        var did: [String] = []
        func click(isField: Bool = true, isDropDown: Bool, takesTheCursor: Bool = true, opens: Bool = true) -> String? {
            did = []
            return Executor.clickField(isField: isField, isDropDown: isDropDown, focus: { did.append("cursor"); return takesTheCursor },
                                       press: { did.append("press"); return opens })
        }
        #expect(click(isDropDown: true) == "ax-press" && did == ["cursor", "press"])
        #expect(click(isDropDown: false) == "ax-focus" && did == ["cursor"])
        #expect(click(isDropDown: true, opens: false) == "ax-focus")
        #expect(click(isDropDown: true, takesTheCursor: false) == nil && did == ["cursor"], "then it is clicked where it stands")
        #expect(click(isField: false, isDropDown: false) == nil && did.isEmpty)
    }

    @MainActor @Test func anAddressWaitsForTheAppThatWasJustChosen() async {
        func opened(after answers: [Bool?], tries: Int = 40) async -> (opened: Bool, asked: Int) {
            var left = answers, asked = 0, opened = false
            ClientSession.whenKnown(tries: tries, isComing: { asked += 1; return left.count > 1 ? left.removeFirst() : left[0] }) { opened = true }
            for _ in 0..<40 where !opened { try? await Task.sleep(for: .milliseconds(25)) }
            return (opened, asked)
        }
        #expect(await opened(after: [false]) == (true, 1), "nothing to wait for")
        #expect(await opened(after: [true, true, false]) == (true, 3))
        #expect(await opened(after: [true], tries: 2) == (true, 3), "it doesn't wait for ever; the refusal says why")
        #expect(await opened(after: [true, nil]) == (false, 2), "stopped while it waited")
    }
}
