import AppKit
import ApplicationServices
import Foundation
import Testing
@testable import XdiveClient
@testable import XdiveCore

/// Only fake AX attributes and a recording poster. No app is opened.
@Suite struct BackgroundSelectAllTests {
    final class Field {
        var value = "海棠"
        var range = NSRange(location: 2, length: 0)
        var focused = true
        var writes: [String] = []
        var reads = 0

        func field() -> Executor.AXTextField {
            var field = Executor.AXTextField(readValue: { self.reads += 1; return self.value }, isSettable: { _ in true },
                set: { attribute, text in
                    self.writes.append(attribute)
                    self.value = attribute == kAXValueAttribute ? text :
                        (self.value as NSString).replacingCharacters(in: self.range, with: text)
                    self.range = NSRange(location: self.value.utf16.count, length: 0)
                    return true
                })
            field.readRange = { self.range }
            field.setRange = { self.range = $0; return true }
            return field
        }
    }

    func executor(_ poster: RecordingPoster = RecordingPoster()) -> Executor {
        let ex = Executor(mode: .background, poster: poster)
        ex.resolveOpen = { _ in .app(path: "/tmp/FixtureApp.app") }
        ex.performOpen = { _, _ in nil }
        ex.runningPID = { _ in 42 }
        let window = Executor.BackgroundWindow(pid: 42, wid: 81, bounds: .zero)
        ex.windowWithKeys = { _ in window }
        ex.windowByID = { pid, id in pid == window.pid && id == window.wid ? window : nil }
        ex.identity = { ProcessIdentity(pid: $0, startSec: 1, startUsec: 0) }
        _ = ex.execute(.open(target: "FixtureApp"), mapping: nil)  // route plain type to the stub pid
        ex.axTypeSettleTimeout = 0
        return ex
    }

    @Test func onlyAnExactSelectAllWithoutHeldInputMatches() {
        var held = HeldState()
        #expect(Executor.isSelectAll(["cmd", "a"], held: held))
        #expect(Executor.isSelectAll(["rightcmd", "a"], held: held))
        for keys in [["cmd", "c"], ["cmd", "shift", "a"], ["a"], ["control", "a"]] {
            #expect(!Executor.isSelectAll(keys, held: held))
        }
        held.keys = ["shift"]
        #expect(!Executor.isSelectAll(["cmd", "a"], held: held))
    }

    @Test func replacingIdenticalTextNeverAppends() {
        let ex = executor(), input = Field()
        input.value = "松竹🍎"
        for text in ["海棠", "海棠"] {
            let out = ex.selectAll(field: input.field(), pid: 42, planned: []) { _ in input.focused }
            #expect(out.ok && out.via == "ax-select-all")
            #expect(input.range == NSRange(location: 0, length: input.value.utf16.count))
            #expect(ex.execute(.type(text: text), mapping: nil).ok)
            #expect(input.value == text && ex.selectedAll == nil)
        }
        #expect(input.writes == [kAXSelectedTextAttribute, kAXSelectedTextAttribute])
        #expect(ex.postedCount == 0)
    }

    /// The words were replaced, the AI heard "ok", and Return never went out.
    @Test func aReturnAtTheEndIsPressedAfterTheWordsAreReplaced() {
        let poster = RecordingPoster(), ex = executor(poster), input = Field()
        ex.buttonUnderKey = { _, _, _ in nil }
        func types(_ text: String) -> [String] {
            _ = ex.selectAll(field: input.field(), pid: 42, planned: []) { _ in true }
            let before = poster.log.count
            #expect(ex.execute(.type(text: text), mapping: nil).ok)
            return poster.log.dropFirst(before).map { "\($0.0.kind.rawValue) \($0.0.key ?? "")" }
        }
        ex.writesInOneLine = { _ in true }
        #expect(types("Berlin\n") == ["key_down return", "key_up return"] && input.value == "Berlin")
        #expect(types("\n") == ["key_down return", "key_up return"] && input.value == "Berlin", "Return alone replaces nothing")
        #expect(types("Bonn").isEmpty && input.value == "Bonn" && ex.held.isEmpty)
        ex.writesInOneLine = { _ in false }
        #expect(types("Berlin\n").isEmpty && input.value == "Berlin\n", "in a larger text it begins the next line")

        // Return would press a button of the form. Until that is judged nothing changes, and what was selected still is.
        ex.writesInOneLine = { _ in true }
        ex.buttonUnderKey = { _, _, _ in KeyOnButton() }
        _ = ex.selectAll(field: input.field(), pid: 42, planned: []) { _ in true }
        let before = poster.log.count
        #expect(ex.execute(.type(text: "Rom\n"), mapping: nil).error == "needs_a_look")
        #expect(input.value == "Berlin\n" && ex.selectedAll != nil && poster.log.count == before)
    }

    @Test func elementReplacementChecksTheTargetAndUsesValueWithoutAppending() throws {
        let ex = executor(), input = Field()
        var field = input.field()
        field.isSettable = { $0 != kAXSelectedTextAttribute }
        // This handle only distinguishes an element request from a plain type.
        // No AX attribute is queried.
        let node = AXNode.application(pid: ProcessInfo.processInfo.processIdentifier)
        for same in [false, true] {
            _ = ex.selectAll(field: field, pid: 42, planned: []) { $0 == nil || same }
            let selection = try #require(ex.selectedAll)
            let out = ex.replaceSelection(selection, text: "新月", pid: 42, requested: node, planned: [])
            #expect(out.ok == same)
            #expect(input.value == (same ? "新月" : "海棠"))
        }
        #expect(input.writes == [kAXValueAttribute])
    }

    @Test func changedProcessFocusValueOrRangeRefusesTheWrite() {
        for change in ["pid", "focus", "value", "range"] {
            let ex = executor(), input = Field()
            _ = ex.selectAll(field: input.field(), pid: change == "pid" ? 41 : 42, planned: []) { _ in input.focused }
            if change == "focus" { input.focused = false }
            if change == "value" { input.value = "海风" }  // same length
            if change == "range" { input.range = NSRange(location: 2, length: 0) }
            #expect(ex.execute(.type(text: "新月"), mapping: nil).error == "stale_target")
            #expect(ex.selectedAll == nil && input.writes.isEmpty && ex.postedCount == 0)
        }
    }

    @Test func ignoredSelectionOrWriteIsNeverRetriedAsAnAppend() {
        let ex = executor(), input = Field()
        var field = input.field()
        field.setRange = { _ in true }
        #expect(ex.selectAll(field: field, pid: 42, planned: []) { _ in true }.error == "selection_unverified")
        #expect(ex.selectedAll == nil)
        field = input.field()
        field.set = { attr, _ in input.writes.append(attr); return true }
        _ = ex.selectAll(field: field, pid: 42, planned: []) { _ in true }
        #expect(ex.execute(.type(text: "新月"), mapping: nil).error == "replacement_unverified")
        #expect(input.writes.count == 1 && ex.postedCount == 0)
    }

    @Test func stopAndInterveningCommandsDiscardTheSelection() {
        let ex = executor(), input = Field()
        _ = ex.selectAll(field: input.field(), pid: 42, planned: []) { _ in true }
        ex.releaseAll()
        #expect(ex.selectedAll == nil)
        _ = ex.selectAll(field: input.field(), pid: 42, planned: []) { _ in true }
        _ = ex.execute(.say(text: "next"), mapping: nil)
        #expect(ex.selectedAll == nil)
    }

    @Test func secureValueIsNeverRead() {
        let ex = Executor(mode: .background, poster: RecordingPoster()), input = Field()
        var secure = input.field()
        secure.isSecure = true
        #expect(!ex.selectAll(field: secure, pid: 42, planned: []) { _ in true }.ok)
        #expect(ex.axType("example", field: secure, planned: [])?.ok == true)
        #expect(input.reads == 0)
    }

    @Test func windowTargetedScrollEventPreservesWindowLocationAndScrollDeltas() throws {
        let win = Executor.BackgroundWindow(
            pid: 9999,
            wid: 4242,
            bounds: CGRect(x: 100, y: 80, width: 1200, height: 800)
        )
        let point = CGPoint(x: 860, y: 440)
        let mainScreenH: CGFloat = 1117

        let cg = try #require(
            Executor.makeWindowTargetedScrollEvent(
                dx: 2,
                dy: -18,
                flags: 0,
                point: point,
                window: win,
                mainScreenHeight: mainScreenH,
                eventNumber: 7
            )
        )

        #expect(cg.type == .scrollWheel)
        #expect(cg.getIntegerValueField(Executor.windowIDField) == 4242)
        #expect(cg.getIntegerValueField(.eventSourceUserData) == Xdive.eventTag)
        #expect(cg.getIntegerValueField(.scrollWheelEventIsContinuous) == 0)
        #expect(cg.getIntegerValueField(.scrollWheelEventDeltaAxis1) == -18)
        #expect(cg.getIntegerValueField(.scrollWheelEventDeltaAxis2) == 2)
        #expect(cg.getIntegerValueField(.scrollWheelEventPointDeltaAxis1) == -180)
        #expect(cg.getIntegerValueField(.scrollWheelEventPointDeltaAxis2) == 20)
        #expect(cg.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1) == -18.0)
        #expect(cg.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2) == 2.0)

        // Unpacking via NSEvent must preserve valid windowNumber and positive window-local coordinates
        // (regression: raw CGEvent(scrollWheelEvent2Source:) or setting cg.location left locInWin at (-1, h+1)).
        let ns = try #require(NSEvent(cgEvent: cg))
        #expect(ns.type == .scrollWheel)
        #expect(ns.windowNumber == 4242)
        #expect(ns.locationInWindow.x == 760)
        #expect(ns.locationInWindow.y == mainScreenH - 360)
        #expect(ns.scrollingDeltaY == -18)
        #expect(ns.scrollingDeltaX == 2)
    }
}
