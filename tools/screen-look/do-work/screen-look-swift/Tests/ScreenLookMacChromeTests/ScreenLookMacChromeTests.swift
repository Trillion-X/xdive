import CoreGraphics
import SwiftUI
import XCTest
@testable import ScreenLookMacChrome

final class ScreenLookMacChromeTests: XCTestCase {
    func testFourEdgePopoverBubbleProducesNonEmptyPaths() {
        let rect = CGRect(x: 0, y: 0, width: 240, height: 140)
        for edge in [Edge.top, .bottom, .leading, .trailing] {
            let shape = PopoverBubbleShape(arrowOffsetX: 48, arrowEdge: edge)
            let path = shape.path(in: rect)
            XCTAssertFalse(path.isEmpty, "Bubble path should be non-empty for edge \(edge)")
        }
    }

    func testDockAndRedockGeometryMath() {
        XCTAssertFalse(ScreenLookDockMath.shouldTearOff(dragDistance: 10))
        XCTAssertTrue(ScreenLookDockMath.shouldTearOff(dragDistance: 22))

        let visible = CGRect(x: 0, y: 40, width: 1440, height: 835)
        let btn = CGRect(x: 1180, y: 875, width: 28, height: 24)
        let docked = ScreenLookDockMath.computeDockedFrame(size: CGSize(width: 356, height: 420), buttonFrame: btn, visibleFrame: visible)
        XCTAssertTrue(docked.frame.maxX <= visible.maxX - 8)
        XCTAssertEqual(docked.arrowOffsetX, btn.midX - docked.frame.minX, accuracy: 0.5)
        XCTAssertTrue(ScreenLookDockMath.shouldSnapToRedock(panelFrame: docked.frame, buttonFrame: btn, visibleFrame: visible))

        let farAway = CGRect(x: 100, y: 120, width: 356, height: 420)
        XCTAssertFalse(ScreenLookDockMath.shouldSnapToRedock(panelFrame: farAway, buttonFrame: btn, visibleFrame: visible))
    }

    func testLosslessVoiceTranscriptPreservesWordsAcross30SecondReset() {
        var acc = VoiceTranscriptAccumulator()
        XCTAssertEqual(acc.ingest("OK so I like to use neon and helium for coding"), "OK so I like to use neon and helium for coding")
        // Simulate macOS SFSpeechRecognizer silent utterance reset after ~30 seconds
        let afterReset = acc.ingest("and then audit with reviewers")
        XCTAssertEqual(afterReset, "OK so I like to use neon and helium for coding and then audit with reviewers")
        // Simulate empty clear at pause boundary
        let afterClear = acc.ingest("")
        XCTAssertEqual(afterClear, "OK so I like to use neon and helium for coding and then audit with reviewers")
        let finalText = acc.ingest("zero words lost", isFinal: true)
        XCTAssertEqual(finalText, "OK so I like to use neon and helium for coding and then audit with reviewers zero words lost")
    }

    func testMultiTargetDeliveryReceiptNeverFakesAllSuccess() {
        let receipt = MultiTargetDeliveryReceipt(
            requestedTarget: "all",
            deliveries: [
                TargetDeliveryEntry(targetId: "youtube", label: "YT", status: .needsAuth),
                TargetDeliveryEntry(targetId: "x", label: "X", status: .delivered),
                TargetDeliveryEntry(targetId: "twitch", label: "TW", status: .needsAuth),
                TargetDeliveryEntry(targetId: "instagram", label: "IG", status: .delivered),
            ]
        )
        XCTAssertEqual(receipt.echoTargetId, "all")
        XCTAssertFalse(receipt.allSucceeded)
        XCTAssertTrue(receipt.anyDelivered)
        XCTAssertEqual(receipt.honestSummary(missingActionHint: "need SSN sign-in"), "Sent to X, IG · YT, TW need SSN sign-in")
    }

    @MainActor
    func testHoverPopoverPanelZeroArgInitStaysAbovePopUpMenuLevel() {
        let panel = ScreenLookHoverPopoverPanel()
        XCTAssertGreaterThan(
            panel.level.rawValue,
            NSWindow.Level.popUpMenu.rawValue,
            "Hover popover panel must float above .popUpMenu PopoverPanel (never NSWindow.init() level 0)"
        )
        XCTAssertTrue(panel.styleMask.contains(.borderless))
        XCTAssertTrue(panel.styleMask.contains(.nonactivatingPanel))
        XCTAssertFalse(panel.isOpaque)
        XCTAssertFalse(panel.hidesOnDeactivate)
        XCTAssertTrue(panel.isFloatingPanel)
    }
}
